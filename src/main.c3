module git_heatmap;

import std::io;
import std::encoding::json;
import std::collections::object;
import std::time::datetime;
import curl;


struct Theme
{
	String[5] levels;
}

struct DayCell
{
	uint count;
	char level;
}

struct HeatMap
{
	DateTime start_date;
	DayCell[365] cells;
}

fn void HeatMap.init(&self)
{
	TzDateTime tz_dt    = datetime::now().to_local();
	DateTime start_date = datetime::at(tz_dt.year, tz_dt.month, tz_dt.day).add_days(-364);
	*self = {
		.start_date = start_date,
		.cells = {},
	};
}

fn void HeatMap.add(&self, DateTime date, uint count)
{
	int offset = (int)((date - self.start_date) / time::DAY);
	if (offset < 0 || offset >= self.cells.len) return;

	self.cells[offset].count += count;
}

fn void HeatMap.compute_levels(&self)
{
	uint max_count = 0;
	foreach (&cell : self.cells)
	{
		max_count = max(max_count, cell.count);
	}
	if (max_count == 0) return;

	foreach (&cell : self.cells)
	{
		cell.level = (char)((cell.count * 4 + max_count - 1) / max_count);
	}
}


fn DateTime? parse_iso_date(String date)
{
	@pool()
	{
		String[] ymd = date.tsplit("-");
		int year     = ymd[0].to_int()!;
		Month month  = Month::from_ordinal(ymd[1].to_int()! - 1);
		int day      = ymd[2].to_int()!;
		return datetime::at(year, month, day);
	};
}

fn usz write_to_dstring(char* buffer, usz size, usz elem_count, void* user_data)
{
	usz total     = size * elem_count;
	DString* resp = (DString*)user_data;
	resp.append(buffer[:total]);
	return total;
}

fn Object*? fetch_json(Allocator allocator, Curl* curl, ZString url)
{
	DString resp;
	resp.init(allocator);
	defer resp.free();

	curl::easy_setopt(curl, WRITEFUNCTION, &write_to_dstring);
	curl::easy_setopt(curl, WRITEDATA, &resp);
	curl::easy_setopt(curl, URL, url);
	curl::easy_perform(curl);

	return json::parse(allocator, resp.str_view());
}

fn void? fetch_codeberg(Curl* curl, String username, HeatMap* heatmap)
{
	@pool()
	{
		ZString url       = string::tformat_zstr("https://codeberg.org/api/v1/users/%s/heatmap", username);
		Object* resp_json = fetch_json(tmem, curl, url)!;
		foreach (item : resp_json.array)
		{
			int128 timestamp     = item.get("timestamp")!.i;
			int128 contributions = item.get("contributions")!.i;

			DateTime dt = datetime::from_time((Time)time::sec((long)timestamp)).to_local();
			dt = datetime::at(dt.year, dt.month, dt.day);

			heatmap.add(dt, (uint)contributions);
		}
	};
}

fn void? fetch_gitlab(Curl* curl, String username, HeatMap* heatmap)
{
	@pool()
	{
		ZString url       = string::tformat_zstr("https://gitlab.com/users/%s/calendar.json", username);
		Object* resp_json = fetch_json(tmem, curl, url)!;
		resp_json.@each_entry(; key, value)
		{
			DateTime dt = parse_iso_date(key)!;

			heatmap.add(dt, (uint)value.i);
		};
	};
}

fn void? fetch_github(Curl* curl, String username, HeatMap* heatmap)
{
	@pool()
	{
		ZString url       = string::tformat_zstr("https://github-contributions-api.jogruber.de/v4/%s?y=last", username);
		Object* resp_json = fetch_json(tmem, curl, url)!;
		foreach (contribution : resp_json.get("contributions")!.array)
		{
			String date  = contribution.get("date")!.s;
			int128 count = contribution.get("count")!.i;

			if (count <= 0) continue;

			DateTime dt = parse_iso_date(date)!;

			heatmap.add(dt, (uint)count);
		}
	};
}

fn void? render_svg(HeatMap* heatmap, Theme* theme, OutStream out)
{
	uint total    = 0;
	int rows      = 7;
	int start_row = (heatmap.start_date.weekday.ordinal + 1) % rows;
	int cols      = (start_row + heatmap.cells.len + rows - 1) / rows;

	int cell_size   = 10;
	int cell_gap    = 2;
	int font_size   = 9;
	int pad         = 8;
	int section_gap = 6;

	int grid_w    = cols * (cell_size + cell_gap) - cell_gap;
	int grid_h    = rows * (cell_size + cell_gap) - cell_gap;
	int month_h   = font_size;
	int weekday_w = 20;
	int footer_h  = max(font_size, cell_size);

	int grid_x    = pad + weekday_w + section_gap;
	int grid_y    = pad + month_h + section_gap;
	int month_x   = grid_x;
	int month_y   = pad;
	int weekday_x = pad;
	int weekday_y = grid_y;
	int footer_x  = grid_x;
	int footer_y  = grid_y + grid_h + section_gap;

	int width  = grid_x + grid_w + pad;
	int height = footer_y + footer_h + pad;

	@pool()
	{
		DString svg;
		svg.tinit();

		svg.appendfn(
			`<svg width="%d" height="%d" viewBox="0 0 %d %d" xmlns="http://www.w3.org/2000/svg">`,
			width,
			height,
			width,
			height,
		);

		svg.appendfn(`<style>
  svg {
    max-width: 100%%;
    height: auto;
  }
  text {
    font-size: %dpx;
    font-family: sans-serif;
    fill: #a5adcb;
  }
</style>`, font_size);

		// background
		svg.appendfn(`<rect width="%d" height="%d" rx="2" fill="#24273a" />`, width, height);

		// month
		svg.appendfn(`<g transform="translate(%d, %d)">`, month_x, month_y);
		int min_cols     = 2;
		Month prev_month = heatmap.start_date.month;

		int check_offset = (min_cols - 1) * rows - start_row;
		if (heatmap.start_date.add_days(check_offset).month == prev_month)
		{
			svg.appendfn(
				`  <text x="0" y="%d" dominant-baseline="central">%s</text>`,
				month_h / 2,
				heatmap.start_date.month.abbrev,
			);
		}

		for (int col = 1; col <= cols - min_cols; col++)
		{
			int offset  = col * rows - start_row;
			Month month = heatmap.start_date.add_days(offset).month;

			if (prev_month != month)
			{
				int x = col * (cell_size + cell_gap);
				svg.appendfn(
					`  <text x="%d" y="%d" dominant-baseline="central">%s</text>`,
					x,
					month_h / 2,
					month.abbrev,
				);
				prev_month = month;
			}
		}
		svg.appendfn(`</g>`);

		// weekday
		svg.appendfn(
			`<g transform="translate(%d, %d)">
  <text x="0" y="%d" dominant-baseline="central">Mon</text>
  <text x="0" y="%d" dominant-baseline="central">Wed</text>
  <text x="0" y="%d" dominant-baseline="central">Fri</text>
</g>`,
			weekday_x,
			weekday_y,
			(cell_size + cell_gap) * 1 + cell_size / 2,
			(cell_size + cell_gap) * 3 + cell_size / 2,
			(cell_size + cell_gap) * 5 + cell_size / 2,
		);

		// grid
		svg.appendfn(`<g transform="translate(%d, %d)">`, grid_x, grid_y);
		foreach (int idx, &cell : heatmap.cells)
		{
			total += cell.count;

			int col = (start_row + idx) / rows;
			int row = (start_row + idx) % rows;

			int x = col * (cell_size + cell_gap);
			int y = row * (cell_size + cell_gap);

			String fill = theme.levels[cell.level];

			svg.appendfn(
				`  <rect x="%d" y="%d" rx="2" width="%d" height="%d" fill="%s" />`,
				x,
				y,
				cell_size,
				cell_size,
				fill,
			);
		}
		svg.appendfn(`</g>`);


		// footer
		int legend_gap = 5;

		int more_w   = 25;
		int levels_w = (int)theme.levels.len * (cell_size + cell_gap) - cell_gap;

		int more_x   = grid_w - more_w;
		int levels_x = more_x - legend_gap - levels_w;
		int less_x   = levels_x - legend_gap;

		int text_y   = footer_h / 2;
		int levels_y = (footer_h - cell_size) / 2;

		svg.appendfn(`<g transform="translate(%d, %d)">`, footer_x, footer_y);
		svg.appendfn(
			`  <text x="0" y="%d" dominant-baseline="central">%d contributions in the last 12 months</text>`,
			text_y,
			total,
		);

		svg.appendfn(
			`  <text x="%d" y="%d" dominant-baseline="central" text-anchor="end">Less</text>`,
			less_x,
			text_y,
		);
		foreach (int idx, level : theme.levels)
		{
			svg.appendfn(
				`  <rect x="%d" y="%d" rx="2" width="%d" height="%d" fill="%s" />`,
				levels_x + idx * (cell_size + cell_gap),
				levels_y,
				cell_size,
				cell_size,
				level,
			);
		}
		svg.appendfn(
			`  <text x="%d" y="%d" dominant-baseline="central">More</text>`,
			more_x,
			text_y,
		);
		svg.appendfn(`</g>`);

		svg.append(`</svg>`);

		out.write(svg.str_view())!;
	};
}

fn int main()
{
	HeatMap heatmap;
	heatmap.init();

	Curl* curl = curl::easy_init();
	defer curl::easy_cleanup(curl);

	fetch_codeberg(curl, "13m0n4de", &heatmap)!!;
	fetch_gitlab(curl, "13m0n4de", &heatmap)!!;
	fetch_github(curl, "13m0n4de", &heatmap)!!;

	heatmap.compute_levels();

	Theme theme;
	theme.levels = { "#363a4f", "#4d6d74", "#649393", "#78b6b0", "#8bd5ca" };
	render_svg(&heatmap, &theme, io::stdout())!!;

	return 0;
}
