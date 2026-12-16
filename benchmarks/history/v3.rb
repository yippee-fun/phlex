# frozen_string_literal: true

# The same scenarios written against Phlex 3.0.0, producing the same HTML.
module V3
	class Nav < Phlex::HTML
		def view_template
			nav id: "main_nav" do
				ul do
					li { a(href: "/") { "Home" } }
					li { a(href: "/about") { "About" } }
					li { a(href: "/contact") { "Contact" } }
				end
			end
		end
	end

	class Layout < Phlex::HTML
		def initialize(title: "Example")
			@title = title
		end

		def view_template(&)
			html do
				head do
					title { @title }
					meta name: "viewport", content: "width=device-width,initial-scale=1"
					link href: "/assets/tailwind.css", rel: "stylesheet"
				end

				body class: "bg-zinc-100" do
					nav id: "main_nav", class: "p-5" do
						ul do
							li(class: "p-5") { a(href: "/") { "Home" } }
							li(class: "p-5") { a(href: "/about") { "About" } }
							li(class: "p-5") { a(href: "/contact") { "Contact" } }
						end
					end

					div(class: "container mx-auto p-5", &)
				end
			end
		end
	end

	class Page < Phlex::HTML
		def view_template
			render Layout do
				h1 { "Hi" }

				5.times do
					div do
						10.times do
							a(href: "something") { "Test" }
						end
					end
				end

				table do
					thead do
						10.times do
							tr do
								th { "Hi" }
							end
						end
					end

					tbody do
						100.times do
							tr id: "something", class: "a b c d e f g" do
								10.times do
									td class: "f g h i j k l" do
										span { "Test" }
									end
								end
							end
						end
					end
				end
			end
		end
	end

	class ProductCard < Phlex::HTML
		def initialize(product:)
			@product = product
		end

		def view_template
			article id: "product-#{@product[:id]}", class: "card" do
				h3 { a(href: @product[:url]) { @product[:name] } }
				p(class: "price") { @product[:price] }
				p(class: "stock") { "#{@product[:stock]} in stock" }
				ul class: "tags" do
					@product[:tags].each { |tag| li(class: "tag") { tag } }
				end
				button(type: "button", class: "btn btn-primary") { "Add to basket" }
			end
		end
	end

	class Catalogue < Phlex::HTML
		def view_template
			render Layout.new(title: "Catalogue") do
				h1 { "Products" }
				section class: "grid" do
					BenchData::PRODUCTS.each do |product|
						render ProductCard.new(product:)
					end
				end
			end
		end
	end

	class UserTable < Phlex::HTML
		def view_template
			table class: "users" do
				thead do
					tr do
						th { "Name" }
						th { "Email" }
						th { "Role" }
						th { "Bio" }
					end
				end
				tbody do
					BenchData::USERS.each do |user|
						tr class: "row role-#{user[:role]}" do
							td { user[:name] }
							td { a(href: "mailto:#{user[:email]}") { user[:email] } }
							td { user[:role] }
							td { user[:bio] }
						end
					end
				end
			end
		end
	end

	class Article < Phlex::HTML
		def view_template
			article class: "prose" do
				header do
					h1 { "A long article with <escaped> & \"quoted\" text" }
					p(class: "byline") { "By Someone" }
				end
				BenchData::PARAGRAPHS.each_with_index do |text, i|
					h2 { "Section #{i}" } if i % 5 == 0
					p { text }
				end
			end
		end
	end

	class Form < Phlex::HTML
		def view_template
			form action: "/submit", method: "post", class: "form" do
				BenchData::FIELDS.each do |field|
					div class: "field" do
						label(for: field[:name]) { field[:label] }
						input id: field[:name], name: field[:name], type: field[:type], value: field[:value], placeholder: field[:placeholder], class: "input"
					end
				end
				button(type: "submit", class: "btn") { "Submit" }
			end
		end
	end

	class Box < Phlex::HTML
		def view_template(&)
			div(class: "box", &)
		end
	end

	class Nested < Phlex::HTML
		def initialize(depth:)
			@depth = depth
		end

		def view_template
			if @depth.zero?
				span { "leaf" }
			else
				render Box do
					render Nested.new(depth: @depth - 1)
				end
			end
		end
	end

	class Deep < Phlex::HTML
		def view_template
			10.times { render Nested.new(depth: 10) }
		end
	end
end
