# Scenarios written against Phlex at 54473be (25 July 2022): Phlex::Component, `template`, positional text content, `component`.
# No frozen_string_literal: this version mutates class strings in place.

module First
	class Nav < Phlex::Component
		def template
			nav id: "main_nav" do
				ul do
					li { a "Home", href: "/" }
					li { a "About", href: "/about" }
					li { a "Contact", href: "/contact" }
				end
			end
		end
	end

	class Layout < Phlex::Component
		def initialize(title: "Example")
			super
		end

		def template(&)
			html do
				head do
					title @title
					meta name: "viewport", content: "width=device-width,initial-scale=1"
					link href: "/assets/tailwind.css", rel: "stylesheet"
				end

				body class: "bg-zinc-100" do
					nav id: "main_nav", class: "p-5" do
						ul do
							li(class: "p-5") { a "Home", href: "/" }
							li(class: "p-5") { a "About", href: "/about" }
							li(class: "p-5") { a "Contact", href: "/contact" }
						end
					end

					div(class: "container mx-auto p-5", &)
				end
			end
		end
	end

	# The page from bench.rb (29 July 2022)
	class Page < Phlex::Component
		def template
			component Layout do
				h1 "Hi"

				5.times do
					div do
						10.times do
							a "Test", href: "something"
						end
					end
				end

				table do
					thead do
						10.times do
							tr do
								th "Hi"
							end
						end
					end

					tbody do
						100.times do
							tr id: "something", class: "a b c d e f g" do
								10.times do
									td class: "f g h i j k l" do
										span "Test"
									end
								end
							end
						end
					end
				end
			end
		end
	end

	class ProductCard < Phlex::Component
		def initialize(product:)
			super
		end

		def template
			article id: "product-#{@product[:id]}", class: "card" do
				h3 { a @product[:name], href: @product[:url] }
				p @product[:price], class: "price"
				p "#{@product[:stock]} in stock", class: "stock"
				ul class: "tags" do
					@product[:tags].each { |tag| li tag, class: "tag" }
				end
				button "Add to basket", type: "button", class: "btn btn-primary"
			end
		end
	end

	class Catalogue < Phlex::Component
		def template
			component Layout, title: "Catalogue" do
				h1 "Products"
				section class: "grid" do
					BenchData::PRODUCTS.each do |product|
						component ProductCard, product: product
					end
				end
			end
		end
	end

	class UserTable < Phlex::Component
		def template
			table class: "users" do
				thead do
					tr do
						th "Name"
						th "Email"
						th "Role"
						th "Bio"
					end
				end
				tbody do
					BenchData::USERS.each do |user|
						tr class: "row role-#{user[:role]}" do
							td user[:name]
							td { a user[:email], href: "mailto:#{user[:email]}" }
							td user[:role]
							td user[:bio]
						end
					end
				end
			end
		end
	end

	class Article < Phlex::Component
		def template
			article class: "prose" do
				header do
					h1 "A long article with <escaped> & \"quoted\" text"
					p "By Someone", class: "byline"
				end
				BenchData::PARAGRAPHS.each_with_index do |text, i|
					h2 "Section #{i}" if i % 5 == 0
					p text
				end
			end
		end
	end

	class Form < Phlex::Component
		def template
			form action: "/submit", method: "post", class: "form" do
				BenchData::FIELDS.each do |field|
					div class: "field" do
						label field[:label], for: field[:name]
						input id: field[:name], name: field[:name], type: field[:type], value: field[:value], placeholder: field[:placeholder], class: "input"
					end
				end
				button "Submit", type: "submit", class: "btn"
			end
		end
	end

	class Box < Phlex::Component
		def template(&)
			div(class: "box", &)
		end
	end

	class Nested < Phlex::Component
		def initialize(depth:)
			super
		end

		def template
			if @depth.zero?
				span "leaf"
			else
				component Box do
					component Nested, depth: @depth - 1
				end
			end
		end
	end

	class Deep < Phlex::Component
		def template
			10.times { component Nested, depth: 10 }
		end
	end
end
