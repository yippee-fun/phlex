# Shared, deterministic data for both versions.
module BenchData
	PRODUCTS = Array.new(50) do |i|
		{
			id: i,
			name: "Product #{i} <Limited> & \"Special\"",
			price: "£#{(i * 37 % 500) + 0.99}",
			stock: i * 7 % 40,
			tags: ["tag-#{i % 5}", "tag-#{i % 7}", "sale"],
			url: "/products/#{i}?ref=home&utm=bench",
		}
	end

	USERS = Array.new(100) do |i|
		{ name: "User #{i}", email: "user#{i}@example.com", role: ["admin", "editor", "viewer"][i % 3], bio: "Likes <b>bold</b> & \"quotes\" #{i}" }
	end

	PARAGRAPHS = Array.new(20) do |i|
		"Paragraph #{i}: Lorem ipsum dolor sit amet, consectetur adipiscing elit. Sed do eiusmod tempor <incididunt> ut labore & dolore magna aliqua. " * 3
	end

	FIELDS = Array.new(30) do |i|
		{ name: "field_#{i}", label: "Field #{i}", type: ["text", "email", "number"][i % 3], value: "value #{i} \"quoted\"", placeholder: "Enter field #{i}" }
	end
end
