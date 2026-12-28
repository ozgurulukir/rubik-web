# frozen_string_literal: true

module SiteHelpers
  def site_config
    @site_config ||= @config[:site] || @config["site"] || {}
  end

  def config_value(hash, key)
    hash[key.to_sym] || hash[key.to_s]
  end

  def site_title
    config_value(site_config, :title) || "rubik-web"
  end

  def site_tagline
    config_value(site_config, :tagline) || ""
  end

  def site_description
    config_value(site_config, :description) || ""
  end

  def site_version
    config_value(site_config, :version) || ""
  end

  def site_ruby
    config_value(site_config, :ruby_required) || ""
  end

  def site_license
    config_value(site_config, :license) || "MIT"
  end

  def repo_name
    config_value(site_config, :repo_name) || "rubik-web"
  end

  # Override with SITE_BASE_PATH="" when serving from a domain root.
  def base_path
    path = ENV.fetch("SITE_BASE_PATH", config_value(site_config, :base_path) || "/#{repo_name}")
    path = "/#{path}" unless path.empty? || path.start_with?("/")
    path.chomp("/")
  end

  def site_url
    "#{config_value(site_config, :origin).to_s.chomp('/')}#{base_path}"
  end

  def github_url
    config_value(site_config, :github_url)
  end

  def rubygems_url
    config_value(site_config, :rubygems_url)
  end

  # Directory of the compiled HTML file relative to output/, with trailing slash.
  def output_dir(item = @item)
    dir = item.identifier.to_s.sub(/\.md\z/, "").sub(%r{/index\z}, "")
    dir.empty? ? "/" : "#{dir}/"
  end

  # Relative prefix that resolves to the site root from this compiled page.
  # Keeps every internal link and asset working both at /rubik-web/ on GitHub
  # Pages and at / when running `nanoc view` locally.
  def rel_prefix(item = @item)
    "../" * [output_dir(item).count("/") - 1, 0].max
  end

  def rel_url(path, item = @item)
    prefix = rel_prefix(item)
    return prefix.empty? ? "./" : prefix if path.to_s.empty?

    "#{prefix}#{path.to_s.sub(%r{\A/}, '')}"
  end

  def canonical_url(item = @item)
    "#{site_url}#{output_dir(item)}"
  end

  def docs_pages
    @items
      .select { |item| item.identifier.to_s.start_with?("/docs/") && item[:title] }
      .sort_by { |item| [category_rank(item[:category]), item[:order].to_i, item[:title].to_s] }
  end

  def docs_categories
    docs_pages.map { |item| item[:category].to_s }.uniq
  end

  def category_rank(category)
    order = config_value(site_config, :category_order) || []
    order.index(category.to_s) || order.length
  end

  def active_page?(item)
    @item && @item.identifier == item.identifier
  end

  def page_title
    return "#{site_title} — #{site_tagline}" if !@item[:title] || @item[:title] == site_title

    "#{@item[:title]} · #{site_title}"
  end

  def page_description
    @item[:description] || site_description
  end
end

use_helper SiteHelpers
