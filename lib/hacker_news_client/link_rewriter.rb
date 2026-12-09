# frozen_string_literal: true

module ::HackerNewsClient
  # Rewrites links pointing to mirrored news.ycombinator.com items (stories or
  # comments) into relative links on this Discourse instance (`/t/<slug>/<id>`
  # or `/t/<slug>/<id>/<post_number>`). Unmirrored HN items are left untouched.
  module LinkRewriter
    Target =
      Struct.new(:topic_id, :slug, :post_number, keyword_init: true) do
        def relative_url
          Topic.relative_url(topic_id, slug, post_number)
        end
      end

    HN_HOST = "news.ycombinator.com"
    DIGITS_ONLY = /\A\d+\z/
    HN_ITEM_HINT_REGEX = %r{https?://news\.ycombinator\.com/item\b}i
    RAW_HN_LABEL_REGEX = %r{\Ahttps?://news\.ycombinator\.com/item\S*\z}i
    TRAILING_PUNCTUATION_REGEX = /[.,;:!?]+\z/

    MARKDOWN_TOKEN_REGEX =
      /
      (?<fenced>^[ \t]*(?<fence>`{3,}|~{3,})[^\n]*\n.*?(?:^[ \t]*\k<fence>[ \t]*$|\z)) |
      (?<inline_code>(?<ticks>`+)(?:(?!\n\n).)*?\k<ticks>) |
      (?<md_link>\[(?<label>(?:[^\[\]\\]|\\.)*)\]\((?<md_url>https?:\/\/news\.ycombinator\.com\/item[^\s)]*)(?<md_title>(?:\s+"[^"]*")?)\)) |
      (?<autolink><(?<auto_url>https?:\/\/news\.ycombinator\.com\/item[^>\s]*)>) |
      (?<bare_url>https?:\/\/news\.ycombinator\.com\/item[^\s<>)\]]*)
    /imx

    module_function

    def rewrite_markdown(markdown, cache: nil)
      return markdown if markdown.blank? || !markdown.match?(HN_ITEM_HINT_REGEX)

      candidate_ids = collect_markdown_hn_ids(markdown)
      return markdown if candidate_ids.empty?

      targets = resolve_targets(candidate_ids, cache: cache)
      return markdown if targets.empty?

      markdown.gsub(MARKDOWN_TOKEN_REGEX) do |match|
        m = Regexp.last_match
        if m[:fenced] || m[:inline_code]
          match
        elsif m[:md_link]
          rewrite_markdown_link(m[:label], m[:md_url], m[:md_title], targets) || match
        elsif m[:autolink]
          target = target_for_url(m[:auto_url], targets)
          target ? "[#{target.relative_url}](#{target.relative_url})" : match
        elsif m[:bare_url]
          url, trailing = split_trailing_punctuation(m[:bare_url])
          target = target_for_url(url, targets)
          target ? "[#{target.relative_url}](#{target.relative_url})#{trailing}" : match
        else
          match
        end
      end
    end

    def rewrite_cooked!(doc, post = nil)
      return doc unless doc

      links = []
      candidate_ids = []

      doc
        .css("a[href]")
        .each do |anchor|
          next if anchor.ancestors("code, pre").any?

          href = anchor["href"].to_s
          next unless href.match?(HN_ITEM_HINT_REGEX)

          ids = extract_hn_ids(href)
          next if ids.empty?

          links << [anchor, ids]
          candidate_ids.concat(ids)
        end

      return doc if candidate_ids.empty?

      targets = resolve_targets(candidate_ids)
      return doc if targets.empty?

      links.each do |anchor, ids|
        target = ids.lazy.filter_map { |id| targets[id] }.first
        next unless target

        # Preserve the OP's "Discuss on Hacker News" link back to its own HN story.
        next if post&.is_first_post? && target.topic_id == post.topic_id && target.post_number.nil?

        relative = target.relative_url
        anchor["href"] = relative
        anchor.remove_attribute("rel")
        anchor.remove_attribute("target")

        anchor.content = relative if anchor.text.strip.match?(RAW_HN_LABEL_REGEX)
      end

      doc
    end

    def extract_hn_ids(url)
      uri = URI.parse(url.to_s.strip)
      return [] unless uri.is_a?(URI::HTTP)
      return [] unless uri.host&.downcase == HN_HOST
      return [] unless uri.path == "/item" || uri.path == "/item/"

      query_id = Rack::Utils.parse_query(uri.query.to_s)["id"]
      return [] unless query_id.is_a?(String) && query_id.match?(DIGITS_ONLY)

      ids = []
      fragment = uri.fragment
      if fragment.is_a?(String) && fragment.match?(DIGITS_ONLY) && fragment != query_id
        ids << fragment
      end
      ids << query_id
      ids
    rescue URI::InvalidURIError
      []
    end

    def resolve_targets(hn_ids, cache: nil)
      unique_ids = Array(hn_ids).map(&:to_s).uniq
      return {} if unique_ids.empty?

      targets = {}
      uncached = []

      unique_ids.each do |id|
        if cache&.key?(id)
          targets[id] = cache[id]
        else
          uncached << id
        end
      end

      return targets if uncached.empty?

      TopicCustomField
        .joins(:topic)
        .where(name: "hn_id", value: uncached)
        .where(topics: { visible: true, archetype: Archetype.default })
        .pluck("topic_custom_fields.value", "topics.id", "topics.slug")
        .each do |hn_id, topic_id, slug|
          target = Target.new(topic_id: topic_id, slug: slug, post_number: nil)
          targets[hn_id] = target
          cache[hn_id] = target if cache
        end

      remaining = uncached - targets.keys
      if remaining.present?
        PostCustomField
          .joins(post: :topic)
          .where(name: "hn_id", value: remaining)
          .where(
            posts: {
              post_type: Post.types[:regular],
            },
            topics: {
              visible: true,
              archetype: Archetype.default,
            },
          )
          .pluck("post_custom_fields.value", "topics.id", "topics.slug", "posts.post_number")
          .each do |hn_id, topic_id, slug, post_number|
            target = Target.new(topic_id: topic_id, slug: slug, post_number: post_number)
            targets[hn_id] = target
            cache[hn_id] = target if cache
          end
      end

      targets
    end

    def collect_markdown_hn_ids(markdown)
      ids = []
      markdown.scan(MARKDOWN_TOKEN_REGEX) do
        m = Regexp.last_match
        next if m[:fenced] || m[:inline_code]

        raw_url =
          if m[:md_link]
            m[:md_url]
          elsif m[:autolink]
            m[:auto_url]
          elsif m[:bare_url]
            split_trailing_punctuation(m[:bare_url]).first
          end
        ids.concat(extract_hn_ids(raw_url)) if raw_url
      end
      ids.uniq
    end

    def rewrite_markdown_link(label, url, title, targets)
      target = target_for_url(url, targets)
      return nil unless target

      relative = target.relative_url
      new_label = label.strip.match?(RAW_HN_LABEL_REGEX) ? relative : label
      "[#{new_label}](#{relative}#{title})"
    end

    def target_for_url(url, targets)
      extract_hn_ids(url).each do |id|
        target = targets[id]
        return target if target
      end
      nil
    end

    def split_trailing_punctuation(url)
      trailing = url[TRAILING_PUNCTUATION_REGEX].to_s
      return url, "" if trailing.empty?
      [url.delete_suffix(trailing), trailing]
    end
  end
end
