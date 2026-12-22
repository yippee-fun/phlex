# frozen_string_literal: true

# What the compiler knows about the class whose methods it's compiling: which
# bare calls are elements or helpers it can inline, which of those a loaded
# subclass overrides, and whether a bare `Set` in the class body is the
# standard library's. Built once per class body and shared by its methods.
class Phlex::Compiler::Environment
	ELEMENTS_SOURCE_PATH = Phlex::SGML::Elements.instance_method(:register_element).source_location[0]
	HELPER_OWNERS = Set[Phlex::SGML, Phlex::HTML, Phlex::SVG].freeze
	SGML_SOURCE_PATH = Phlex::SGML.instance_method(:plain).source_location[0]
	HELPER_SOURCE_PATHS = Set[
		SGML_SOURCE_PATH,
		Phlex::HTML.instance_method(:doctype).source_location[0],
	].freeze

	METHOD = Kernel.instance_method(:method)
	INSTANCE_VARIABLE_GET = Kernel.instance_method(:instance_variable_get)
	CONST_GET = Module.instance_method(:const_get)
	CONST_DEFINED = Module.instance_method(:const_defined?)
	CONSTANTS = Module.instance_method(:constants)
	AUTOLOAD = Module.instance_method(:autoload?)
	ANCESTORS = Module.instance_method(:ancestors)
	KIT_SOURCE_PATH = Phlex::Kit.instance_method(:const_added).source_location[0]

	Element = Data.define(:tag, :void)

	# What Phlex::HTML#svg's Phlex::SVG runs around its block, which compiled
	# code skips when it inlines the block.
	SVG_RENDER = %i[render? before_template around_template after_template view_template internal_call __render_with_content__ __yield_content__ __implicit_output__].freeze

	# The core methods `new` and render call on the Phlex::SVG, and
	# block_given?, which its render methods and elements ask, by owner.
	# Each as it was when the compiler loaded.
	SVG_CORE = {
		initialize: BasicObject.instance_method(:initialize),
		block_given?: Kernel.instance_method(:block_given?),
	}.freeze

	CLASS_NEW = Class.instance_method(:new)
	MODULE_CASE_EQUALITY = Module.instance_method(:===)

	# The class methods `render(Phlex::SVG.new, &)` calls.
	SVG_CLASS_METHODS = %i[new ===].freeze

	# Everything an inlined svg block relies on besides the elements it calls.
	SVG_DEPENDENCIES = [*SVG_RENDER, *SVG_CORE.keys, *SVG_CLASS_METHODS].freeze

	# The element and helper names whose implementation compiled methods have
	# baked in, by inlining them or by relying on what they return.
	attr_reader :inlined

	# The Phlex::SVG methods an inlined svg block relies on.
	attr_reader :inlined_svg

	# The element names whose `super`, from the class's own override, compiled
	# methods have baked in.
	attr_reader :inlined_super

	# With `inline: false` nothing is recognised, so every method compiles to
	# its original definition. Used to restore a class before it's frozen.
	def initialize(component, standard_set: nil, method_resolver: Phlex::UNBOUND_INSTANCE_METHOD_METHOD.method(:bind_call), refinements: [], nesting: [component], inline: true)
		@component = component
		@nesting = nesting
		@refinements = refinements
		@standard_set = standard_set.nil? ? lexical_standard_set? : standard_set
		@method_resolver = method_resolver
		@inline = inline
		@elements = {}
		@helpers = {}
		@kit_components = {}
		@super_elements = {}
		@inlined = Set.new
		@inlined_svg = Set.new
		@inlined_super = Set.new
	end

	def standard_set? = @standard_set

	# The element a bare call to the method renders, if it's a registered
	# element that no loaded descendant overrides.
	def element(name)
		return unless @inline && kernel_block_given?
		return @elements[name] if @elements.key?(name)

		@elements[name] = resolve_element(name)
	end

	# The element `super` renders from the class's own definition of the
	# method, if that's the registered element. A descendant overriding it
	# doesn't change where `super` goes.
	def super_element(name)
		return unless @inline && kernel_block_given?
		return @super_elements[name] if @super_elements.key?(name)

		@super_elements[name] = resolve_super_element(name)
	end

	# Whether a bare call to the method reaches one of the SGML helpers, such
	# as `plain`, that no loaded descendant overrides.
	def helper?(name)
		return false unless @inline && kernel_block_given?
		return @helpers[name] if @helpers.key?(name)

		@helpers[name] = resolve_helper(name)
	end

	# The path of the constant a bare call to the method renders, if it's the
	# method Phlex::Kit defined for a component in a kit, and no loaded
	# descendant overrides it.
	def kit_component(name)
		return unless @inline
		return @kit_components[name] if @kit_components.key?(name)

		@kit_components[name] = resolve_kit_component(name)
	end

	# An environment for the Phlex::SVG that `svg` renders around its block,
	# if the block can be inlined: while svg is Phlex::HTML's, its super is
	# the registered element, and Phlex::SVG renders as Phlex wrote it.
	def svg_environment
		return @svg_environment if defined?(@svg_environment)

		@svg_environment = (Phlex::Compiler::Environment.new(Phlex::SVG, standard_set: @standard_set, method_resolver: @method_resolver) if inline_svg?)
	end

	private def inline_svg?
		return false unless helper?(:svg) && helper?(:render) && (element = instance_method(:svg).super_method)
		return false unless element.source_location&.first == ELEMENTS_SOURCE_PATH && element.original_name == :svg
		return false unless element.owner.respond_to?(:__element_registry__)

		registry = element.owner.__element_registry__
		return false unless registry.elements[:svg] == "svg" && !registry.void_elements.key?(:svg)
		return false unless sgml_new?
		# render calls it on the Phlex::SVG.
		return false unless Phlex::SVG.public_method_defined?(:internal_call)

		return false unless SVG_CORE.all? { |name, original| core?(instance_method(name, Phlex::SVG), original) }

		SVG_RENDER.all? do |name|
			method = instance_method(name, Phlex::SVG)
			method && method.original_name == name && method.owner == Phlex::SGML && method.source_location&.first == SGML_SOURCE_PATH
		end
	end

	# Whether `render(Phlex::SVG.new, &)` builds and recognises the SVG as Phlex wrote it.
	private def sgml_new?
		Phlex::SVG.singleton_class.public_method_defined?(:new) &&
			core?(instance_method(:new, Phlex::SVG.singleton_class), CLASS_NEW) &&
			core?(instance_method(:===, Phlex::SGML.singleton_class), MODULE_CASE_EQUALITY)
	end

	# Still the core method, unless it was replaced before the compiler loaded
	# on an engine that can't tell.
	private def core?(method, original)
		method == original && Phlex::Compiler::CoreCalls.native?(method)
	end

	# What a constant path names in the class body's lexical scope, wrapped in
	# an array since it can be nil, if every constant on the path is loaded.
	# Only Module's reflection is called, so nothing is autoloaded, no
	# const_missing runs and no module's own const_get does either. Reading a
	# deprecated constant warns, so none is read while those warnings are on.
	def constant_value(names, root:)
		return if Warning[:deprecated]

		first, *rest = names
		owner = root ? (Object if CONST_DEFINED.bind_call(Object, first, false)) : lexical_owner(first)

		rest.reduce(loaded(owner, first)) do |found, name|
			found && loaded(inherited_owner(found[0], name), name)
		end
	end

	private def loaded(owner, name)
		[CONST_GET.bind_call(owner, name, false)] if owner && !AUTOLOAD.bind_call(owner, name, false)
	end

	private def lexical_owner(name)
		@nesting.find { |scope| CONST_DEFINED.bind_call(scope, name, false) } ||
			inherited_owner(@nesting.first || Object, name) ||
			(Object if CONST_DEFINED.bind_call(Object, name, false))
	end

	private def inherited_owner(namespace, name)
		return unless MODULE_CASE_EQUALITY.bind_call(Module, namespace)

		ANCESTORS.bind_call(namespace).find { |ancestor| CONST_DEFINED.bind_call(ancestor, name, false) }
	end

	# An element called on an explicit receiver, so only if it's public.
	def public_element(name)
		element(name) if @component.public_method_defined?(name)
	end

	# Element and helper methods ask block_given? whether they were given a
	# block, so they're only inlined while it's Kernel's.
	def kernel_block_given?
		return @kernel_block_given if defined?(@kernel_block_given)

		@kernel_block_given = standard?(:block_given?, Kernel)
	end

	private def standard?(name, owner)
		(method = instance_method(name)) && method.owner == owner && method.original_name == name && !overridden_by_descendant?(name, owner)
	end

	# Whether `Set` in the class body's lexical scope is ::Set, found by
	# reflection so a `Set` waiting to be autoloaded isn't loaded, and taken
	# not to be ::Set, since reading it would load whatever it is.
	private def lexical_standard_set?
		(found = loaded(lexical_owner(:Set), :Set)) ? ::Set.equal?(found[0]) : false
	end

	private def resolve_element(name)
		return unless (method = instance_method(name)) && (element = registered_element(method, name))
		return if overridden_by_descendant?(name, method.owner)

		element
	end

	# A module prepended to the class can sit in front of its own definition.
	private def resolve_super_element(name)
		method = instance_method(name)
		method = method.super_method until method.nil? || method.owner.equal?(@component)

		registered_element(method.super_method, name) if method
	end

	private def registered_element(method, name)
		return unless method

		owner = method.owner
		return unless owner.respond_to?(:__element_registry__)
		return unless method.source_location&.first == ELEMENTS_SOURCE_PATH && method.original_name == name

		registry = owner.__element_registry__
		return unless (tag = registry.elements[name])

		Element.new(tag:, void: registry.void_elements.key?(name))
	end

	# A kit names `BEGIN` and `END` another way, since they can't be written as
	# constants. The kit's method calls `new` and `render` from its own file,
	# where no refinement applies, so a file with refinements keeps the call.
	# It finds the component through the kit's name if the kit had one when
	# the method was made, which compiled code does with the same calls.
	private def resolve_kit_component(name)
		return if name in :BEGIN | :END
		return if @refinements.any?
		return unless (method = instance_method(name))

		kit = method.owner
		return unless Phlex::Kit === kit && method.source_location&.first == KIT_SOURCE_PATH && method.original_name == name
		return if overridden_by_descendant?(name, kit)

		return unless (path = INSTANCE_VARIABLE_GET.bind_call(kit, :@__phlex_component_paths__)&.[](name))

		path if own_const_get?(path)
	end

	# Whether a constant path can read a kit component: each constant along it
	# is public, and no module has a `const_missing` a private one would reach.
	def constant_path?(path)
		# `::BEGIN` and `::END` are syntax errors.
		return false if path.first in :BEGIN | :END

		path.reduce(Object) do |namespace, name|
			return false unless CONSTANTS.bind_call(namespace, false).include?(name) && METHOD.bind_call(namespace, :const_missing).owner.equal?(Module)

			CONST_GET.bind_call(namespace, name, false)
		end

		true
	end

	# A `const_get` of the module's own could have effects, and arguments are
	# only evaluated first when they could have effects of their own.
	private def own_const_get?(path)
		path.reduce(Object) do |namespace, name|
			return false unless Module === namespace && METHOD.bind_call(namespace, :const_get).owner.equal?(Module)

			CONST_GET.bind_call(namespace, name, false)
		end

		true
	rescue NameError
		false
	end

	private def resolve_helper(name)
		return false unless (method = instance_method(name))

		HELPER_OWNERS.include?(method.owner) && method.original_name == name &&
			HELPER_SOURCE_PATHS.include?(method.source_location&.first) &&
			!overridden_by_descendant?(name, method.owner)
	end

	# A compiled method is inherited, so it must not bake in a method that a
	# loaded subclass overrides.
	private def overridden_by_descendant?(name, owner)
		descendants.any? do |descendant|
			instance_method(name, descendant)&.owner != owner
		end
	end

	private def descendants
		@descendants ||= Phlex::Compiler.descendants_of(@component)
	end

	# The resolver runs in the file's lexical scope, where a refinement of
	# UnboundMethod#bind or Method#call could intercept it. Anything but the
	# named method counts as unresolved, which only keeps the call as it is.
	private def instance_method(name, component = @component)
		method = @method_resolver.call(component, name)
		method if UnboundMethod === method && method.name == name
	rescue
		nil
	end
end
