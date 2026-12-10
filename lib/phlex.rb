# frozen_string_literal: true

require "date"
require "erb"
require "set"
require "zeitwerk"

module Phlex
	# Ruby 3.2 and 3.3 can’t autoload in a non-main Ractor, so call
	# `Phlex::Loader.eager_load` before rendering in one.
	Loader = Zeitwerk::Loader.for_gem.tap do |loader|
		loader.ignore("#{__dir__}/ruby_lsp")
		loader.ignore("#{__dir__}/phlex_native")
		loader.ignore("#{__dir__}/phlex/compiler/scope.rb")

		loader.inflector.inflect(
			"csv" => "CSV",
			"fifo" => "FIFO",
			"fifo_cache_store" => "FIFOCacheStore",
			"html" => "HTML",
			"sgml" => "SGML",
			"svg" => "SVG",
		)

		loader.collapse("#{__dir__}/phlex/errors")
		loader.setup
	end

	Escape = ERB::Escape

	DEPLOYED_AT = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
	CACHED_FILES = Set.new

	# The main Ractor’s attribute cache. Other Ractors can’t read it, so each has its own.
	ATTRIBUTE_CACHE = AttributeCache.new(max_bytesize: 2 ** 20)
	@attribute_cache_max_bytesize = ATTRIBUTE_CACHE.max_bytesize

	# The C extension isn’t built where it can’t be, such as on JRuby or without a compiler.
	begin
		require "phlex_native/phlex_native"
	rescue LoadError
		nil
	end

	UNBOUND_INSTANCE_METHOD_METHOD = Module.instance_method(:instance_method)

	# Filled by the compiler: compiled path => Phlex::Compiler::Generation.
	# Lives here so the runtime can consult it without loading the compiler,
	# and is replaced rather than mutated so any Ractor can read it.
	@compiled_source_maps = {}.freeze

	def self.__compiled_source_maps__ = @compiled_source_maps

	COMPILED_SOURCE_MAPS_MUTEX = Mutex.new

	def self.__add_compiled_source_map__(compiled_path, generation)
		COMPILED_SOURCE_MAPS_MUTEX.synchronize do
			@compiled_source_maps = @compiled_source_maps.merge(compiled_path => generation).freeze
		end
	end

	def self.__remove_compiled_source_maps__(compiled_paths)
		COMPILED_SOURCE_MAPS_MUTEX.synchronize do
			@compiled_source_maps = @compiled_source_maps.except(*compiled_paths).freeze
		end
	end

	# The original line for a location that may be in compiled code.
	def self.__source_line__(location)
		if (generation = @compiled_source_maps[location.path])
			generation.lines[location.lineno] || location.lineno
		else
			location.lineno
		end
	end

	# Rewrites the backtrace of an exception raised in compiled code to name the
	# original lines. It's called on Phlex, not self, because a compiled block
	# can run with any object as self.
	def self.__map_exception__(exception)
		return exception unless (locations = exception.backtrace_locations)

		if BACKTRACE_ACCEPTS_LOCATIONS && __main_ractor__?
			exception.set_backtrace(
				locations.map do |loc|
					if (generation = @compiled_source_maps[loc.path]) && (line = generation.lines[loc.lineno])
						(__compiled_frame__(loc) && __location__(generation.path, line, loc.label)) || loc
					else
						loc
					end
				end
			)
		else
			exception.set_backtrace(
				locations.map do |loc|
					if (generation = @compiled_source_maps[loc.path]) && (line = generation.lines[loc.lineno])
						"#{generation.path}:#{line}:in '#{loc.label}'"
					else
						loc.to_s
					end
				end
			)
		end

		exception
	end

	# Ruby 3.4 lets set_backtrace take locations, which then become the
	# exception's backtrace_locations too.
	BACKTRACE_ACCEPTS_LOCATIONS = begin
		Exception.new.set_backtrace(caller_locations(0, 1))
		true
	rescue TypeError
		false
	end

	LOCATIONS = {}
	LOCATIONS_MUTEX = Mutex.new

	# A real Thread::Backtrace::Location can't be built directly, so one is
	# made by evaluating code at the original path and line that reports its
	# own location, nested the way the label says: in blocks, a rescue or an
	# ensure, inside a method of the same name. The class part of a label
	# isn't reproduced, since that would mean defining a method on the
	# component. Methods implemented in C can't be reproduced at all, so
	# those frames keep their compiled location.
	def self.__location__(path, line, label)
		key = [path, line, label].freeze
		LOCATIONS[key] || LOCATIONS_MUTEX.synchronize do
			LOCATIONS[key] ||= __synthesize_location__(path, line, label)
		end
	end

	# Whether the frame is in one of the generation's compiled methods, rather
	# than a method implemented in C it called, such as Array#each, which
	# takes the location of its caller.
	def self.__compiled_frame__(loc)
		owners = Phlex::Compiler::GENERATION_COMPONENTS[loc.path] or return false
		name = loc.base_label.to_sym
		owners.keys.any? do |component|
			Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name).source_location&.first == loc.path
		rescue ::NameError
			false
		end
	end

	def self.__synthesize_location__(path, line, label)
		wrappers = []
		rest = label

		loop do
			case rest
			when /\Ablock in (.+)\z/m then wrappers << :block; rest = $1
			when /\Ablock \((\d+) levels\) in (.+)\z/m then $1.to_i.times { wrappers << :block }; rest = $2
			when /\Arescue in (.+)\z/m then wrappers << :rescue; rest = $1
			when /\Aensure in (.+)\z/m then wrappers << :ensure; rest = $1
			else break
			end
		end

		owner, name = rest.include?("#") ? rest.split("#", 2) : [nil, rest]
		return unless name.match?(/\A[a-z_][a-zA-Z0-9_]*[?!=]?\z/)

		body = "::Kernel.caller_locations(0, 1).first"
		wrappers.each do |wrapper|
			body = case wrapper
			when :block then "::Kernel.proc { #{body} }.call"
			when :rescue then "begin; ::Kernel.raise ''; rescue; #{body}; end"
			when :ensure then "__l = nil; begin; ensure; __l = #{body}; end; __l"
			end
		end

		locator = Module.new
		locator.module_eval("def #{name}(*); #{body}; end", path, line)
		Object.new.extend(locator).__send__(name)
	rescue ::SyntaxError, ::StandardError
		nil
	end

	ATTRIBUTE_CACHE_EXPANSION_MUTEX = Mutex.new

	# Other Ractors size their caches from the main one, which only it can expand.
	def self.__expand_attribute_cache__(file_path)
		return unless __main_ractor__? && File.exist?(file_path)

		ATTRIBUTE_CACHE_EXPANSION_MUTEX.synchronize do
			unless CACHED_FILES.include?(file_path)
				CACHED_FILES << file_path
				@attribute_cache_max_bytesize = Phlex::ATTRIBUTE_CACHE.expand(File.size(file_path))
			end
		end
	end

	# What a file was like when a class first had a method defined from it, so
	# the compiler can tell the file has changed since and refuse to compile
	# code the class isn't running. A compiled class having one defined means
	# the file is being loaded again, which it may recompile from. Only the
	# main Ractor compiles, so only it records them.
	IVAR_SET = Kernel.instance_method(:instance_variable_set)

	def self.__record_source_stamp__(component, path)
		get = SGML::IVAR_GET
		stamps = get.bind_call(component, :@__phlex_source_stamps__) || IVAR_SET.bind_call(component, :@__phlex_source_stamps__, {})
		return if @compiled_source_maps.key?(path)
		return if stamps.key?(path) && !get.bind_call(component, :@__phlex_compiled__)

		stamps[path] = __source_stamp__(path)
	end

	def self.__source_stamp__(path)
		stat = File.stat(path)
		[stat.size, stat.mtime, stat.ino].freeze
	rescue SystemCallError
		nil
	end

	if !defined?(::Ractor)
		def self.__main_ractor__? = true
	elsif ::Ractor.respond_to?(:main?)
		def self.__main_ractor__? = ::Ractor.main?
	else
		def self.__main_ractor__? = ::Ractor.current == ::Ractor.main
	end

	# __attribute_cache__ is called once per render, so the check is written out in each.
	if defined?(Native)
		# The C extension serialises attributes faster than a cache can look them up, on any Ractor.
		def self.__attribute_cache__ = Native::SerializedAttributes
	elsif !defined?(::Ractor)
		def self.__attribute_cache__ = ATTRIBUTE_CACHE
	elsif ::Ractor.respond_to?(:main?)
		def self.__attribute_cache__ = ::Ractor.main? ? ATTRIBUTE_CACHE : __ractor_attribute_cache__
	else
		def self.__attribute_cache__ = (::Ractor.current == ::Ractor.main) ? ATTRIBUTE_CACHE : __ractor_attribute_cache__
	end

	# A Ractor’s own cache is kept as large as the main one.
	def self.__ractor_attribute_cache__
		max_bytesize = @attribute_cache_max_bytesize
		cache = (::Ractor.current[:__phlex_attribute_cache__] ||= AttributeCache.new(max_bytesize:))
		cache.grow_to(max_bytesize) if cache.max_bytesize < max_bytesize
		cache
	end

	# Generate an HTML string using Phlex’ HTML DSL
	def self.html(&block)
		HTML.call do |component|
			receiver = block.binding.receiver

			receiver.instance_variables.each do |ivar|
				next if component.instance_variable_defined?(ivar)

				value = receiver.instance_variable_get(ivar)
				component.instance_variable_set(ivar, value)
			end

			component.instance_exec(receiver, &block)
		end
	end

	# Generate an SVG string using Phlex’ SVG DSL
	def self.svg(&block)
		SVG.call do |component|
			receiver = block.binding.receiver

			receiver.instance_variables.each do |ivar|
				next if component.instance_variable_defined?(ivar)

				value = receiver.instance_variable_get(ivar)
				component.instance_variable_set(ivar, value)
			end

			component.instance_exec(receiver, &block)
		end
	end
end

def 💪
	Phlex
end
