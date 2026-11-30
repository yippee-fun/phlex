#!/usr/bin/env ruby
# frozen_string_literal: true

# Benchmarks the C attribute serialiser on its own: i/s for each shape of attributes.
#
#   bundle exec rake compile
#   bundle exec ruby --yjit benchmarks/native.rb [--only REGEXP] [--time SECONDS] [--json PATH]
#
# Set PHLEX_LIB to benchmark another checkout’s `lib` directory with the same shapes.

require "optparse"
require "json"

options = { time: 2.0, warmup: 1.0 }

OptionParser.new do |parser|
	parser.on("--only REGEXP") { |value| options[:only] = Regexp.new(value) }
	parser.on("--time SECONDS", Float) { |value| options[:time] = value }
	parser.on("--warmup SECONDS", Float) { |value| options[:warmup] = value }
	parser.on("--json PATH") { |value| options[:json] = value }
end.parse!

$LOAD_PATH.unshift(File.expand_path(ENV["PHLEX_LIB"])) if ENV["PHLEX_LIB"]

require "phlex"
require "benchmark/ips"

abort "The C extension isn’t loaded. Run `bundle exec rake compile` first." unless defined?(Phlex::Native)

Phlex::SGML::Attributes # loads the Ruby fallback, which the extension needs

prose = "The quick brown fox jumps over the lazy dog, again and again, until everyone is tired. " * 4

SHAPES = {
	"class" => { class: "btn btn-primary" },
	"link" => { href: "/items/42", class: "text-sm font-medium text-gray-900 hover:underline" },
	"input" => { type: "email", name: "user[email]", id: "user_email", value: "jane@example.com", required: true, autocomplete: "email", aria_describedby: "user_email_hint" },
	"stimulus" => { class: "btn", data: { controller: "dropdown", action: "click->dropdown#toggle keydown.esc->dropdown#close", dropdown_open_value: false, turbo_frame: "_top" } },
	"aria" => { role: "dialog", aria: { modal: "true", labelledby: "dialog-title", describedby: "dialog-body" }, tabindex: -1 },
	"tokens" => { class: ["card", "card-bordered", nil, ["shadow", "rounded-lg"], :is_active] },
	"numbers" => { width: 1200, height: 630, x: 3.5, tabindex: 0, data: { id: 123456789, count: -42 } },
	"escaped" => { title: %(Say "hello" <b>loudly</b>), alt: %(5 > 3 and 2 < 4), value: %("quoted") },
	"long_text" => { title: prose, content: prose, alt: prose },
	"long_escaped" => { title: %(#{prose}"#{prose}<#{prose}>) },
	"style" => { style: { color: "red", font_size: "12px", margin_top: "4px" } },
	"svg" => { viewbox: "0 0 24 24", fill: "none", stroke: "currentColor", stroke_width: 2, stroke_linecap: "round", stroke_linejoin: "round" },
	"wide" => {
		id: "product-17",
		class: "group relative flex flex-col overflow-hidden rounded-lg border border-gray-200 bg-white",
		data: { controller: "product", product_id_value: 17, product_url_value: "/products/17", action: "mouseenter->product#preview" },
		aria: { label: "Product 17", busy: false },
		href: "/products/17",
		title: "Product 17",
		hidden: false,
		tabindex: 0,
	},
}.freeze

# What compiled templates call for a single dynamic attribute: [method, key, name, value].
CALLS = {
	"attribute" => [:attribute, :class, "class", "btn btn-primary"],
	"attribute_int" => [:attribute, :tabindex, "tabindex", 3],
	"attribute_tokens" => [:attribute, :class, "class", ["btn", nil, "btn-lg"]],
	"reference" => [:reference_attribute, :href, "href", "/items/42"],
}.freeze

fetch = Phlex::Native::SerializedAttributes

results = {}

SHAPES.each do |name, attributes|
	next if options[:only] && !options[:only].match?(name)

	expected = Phlex::SGML::Attributes.generate_attributes(attributes)
	actual = fetch.fetch(attributes) { abort "#{name} fell back to Ruby" }
	abort "#{name} differs:\n  ruby:   #{expected}\n  native: #{actual}" unless expected == actual

	report = Benchmark.ips do |x|
		x.config(time: options[:time], warmup: options[:warmup], quiet: true)
		# Appended as Phlex does, so the cost of reading the result's coderange counts.
		buffer = +""
		x.report(name) do
			buffer << fetch.fetch(attributes) { nil }
			buffer.clear if buffer.bytesize > 1_000_000
		end
	end

	entry = report.entries.first
	results[name] = { ips: entry.ips, error: entry.error_percentage, bytes: expected.bytesize }
	puts format("%-14s %12.0f i/s ±%4.1f%%  %6.0f ns  %5d bytes", name, entry.ips, entry.error_percentage, 1e9 / entry.ips, expected.bytesize)
end

CALLS.each do |name, (method_name, k, attribute_name, v)|
	next if options[:only] && !options[:only].match?(name)

	attributes = Phlex::SGML::Attributes
	expected = attributes.instance_method(method_name).bind_call(attributes, k, attribute_name, v)
	actual = attributes.public_send(method_name, k, attribute_name, v)
	abort "#{name} differs:\n  ruby:   #{expected}\n  native: #{actual}" unless expected == actual

	report = Benchmark.ips do |x|
		x.config(time: options[:time], warmup: options[:warmup], quiet: true)
		buffer = +""
		if method_name == :attribute
			x.report(name) do
				buffer << attributes.attribute(k, attribute_name, v)
				buffer.clear if buffer.bytesize > 1_000_000
			end
		else
			x.report(name) do
				buffer << attributes.reference_attribute(k, attribute_name, v)
				buffer.clear if buffer.bytesize > 1_000_000
			end
		end
	end

	entry = report.entries.first
	results[name] = { ips: entry.ips, error: entry.error_percentage, bytes: expected.bytesize }
	puts format("%-14s %12.0f i/s ±%4.1f%%  %6.0f ns  %5d bytes", name, entry.ips, entry.error_percentage, 1e9 / entry.ips, expected.bytesize)
end

File.write(options[:json], JSON.pretty_generate(results)) if options[:json]
