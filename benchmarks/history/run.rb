# Runs every scenario in one mode and prints JSON. Called by bench.sh, one process per mode.
#
#   ruby [--yjit] run.rb MODE FIRST_LIB V3_LIB NATIVE_DIR [SECONDS]
#   MODE: first | v3-runtime | v3-compiled | v3-native

require "bundler/inline"

gemfile(true, quiet: true) do
	source "https://rubygems.org"
	gem "zeitwerk", "~> 2.7"
	gem "benchmark-ips"
	gem "activesupport" # the first version escapes with ActiveSupport
	gem "refract", "~> 2.0.0" # the 3.0.0 compiler
	gem "erb", ">= 5.0.2"
end

require "json"

mode, first_lib, v3_lib, native_dir, seconds = ARGV
time = (seconds || 5).to_f

if mode == "first"
	$LOAD_PATH.unshift(first_lib)
	require "phlex"
	require_relative "data"
	require_relative "first"
	namespace = First
	version = "54473be (#{Phlex::VERSION}, 25 Jul 2022)"
else
	$LOAD_PATH.unshift(v3_lib)
	$LOAD_PATH.unshift(native_dir) if mode == "v3-native"
	require "phlex"
	native = $LOADED_FEATURES.any? { |f| f.include?("phlex_native") }
	abort "#{mode}: the native extension did not load" if mode == "v3-native" && !native
	abort "#{mode}: the native extension loaded unexpectedly" if mode != "v3-native" && native
	Phlex::HTML.compile(false) if mode == "v3-runtime"
	require_relative "data"
	require_relative "v3"
	namespace = V3
	version = "#{Phlex::VERSION} #{mode.delete_prefix("v3-")}"
end

require "benchmark/ips"

SCENARIOS = %w[Nav Page Catalogue UserTable Article Form Deep]

yjit = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
results = { "mode" => mode, "version" => version, "ruby" => RUBY_DESCRIPTION, "yjit" => !!yjit, "scenarios" => {} }

SCENARIOS.each do |name|
	klass = namespace.const_get(name)
	html = klass.new.call
	results["scenarios"][name] = { "html" => html }

	# Allocations per render, after warming up so that compilation isn't counted.
	5.times { klass.new.call }
	GC.disable
	before = GC.stat(:total_allocated_objects)
	klass.new.call
	allocations = GC.stat(:total_allocated_objects) - before
	GC.enable

	report = Benchmark.ips(quiet: true) do |x|
		x.config(warmup: 2, time:)
		x.report(name) { klass.new.call }
	end
	ips = report.entries.first.stats.central_tendency

	results["scenarios"][name].merge!("bytes" => html.bytesize, "ips" => ips, "allocations" => allocations)
	$stderr.puts "  #{name.ljust(10)} #{ips.round(1).to_s.rjust(12)} i/s  #{allocations.to_s.rjust(7)} objects"
end

puts JSON.generate(results)
