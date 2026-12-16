# Prints a Markdown table from results.json and checks every mode rendered the same HTML.
#
#   ruby compare.rb results.json

require "json"

commas = ->(n) { n.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse }

runs = JSON.parse(File.read(ARGV.fetch(0), encoding: "UTF-8"))

# The first version writes void elements as `<br />` and escapes `&` in attribute values;
# 3.0.0 writes `<br>` and escapes only `"` there. Normalise both before comparing.
normalise = ->(html) { html.gsub(" />", ">").gsub("&amp;", "&") }

runs.group_by { |r| r["yjit"] }.each do |yjit, group|
	first = group.find { |r| r["mode"] == "first" } or next
	puts "### #{group.first["ruby"].split(" [").first}, YJIT #{yjit ? "on" : "off"}"
	puts
	modes = group.reject { |r| r.equal?(first) }
	puts "| Scenario | KB | First (i/s) | " + modes.map { |r| "#{r["version"]} (i/s)" }.join(" | ") + " | Objects: first → " + modes.map { |r| r["mode"].delete_prefix("v3-") }.join(" / ") + " |"
	puts "|---|--:|--:|" + modes.map { "--:" }.join("|") + "|--:|"

	first["scenarios"].each do |name, base|
		cells = modes.map do |r|
			s = r["scenarios"][name]
			warn "#{r["mode"]} #{name}: HTML differs from the first version" unless normalise.(s["html"]) == normalise.(base["html"])
			"#{commas.(s["ips"])} (**#{(s["ips"] / base["ips"]).round(1)}x**)"
		end
		allocations = modes.map { |r| r["scenarios"][name]["allocations"] }.join(" / ")
		puts "| #{name} | #{(base["bytes"] / 1024.0).round(1)} | #{commas.(base["ips"])} | #{cells.join(" | ")} | #{base["allocations"]} → #{allocations} |"
	end
	puts
end
