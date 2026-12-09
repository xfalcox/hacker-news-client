# frozen_string_literal: true

RSpec.describe ::HackerNewsClient::LinkRewriter do
  fab!(:mirrored_topic) { Fabricate(:topic, title: "Show HN: Fast Engine") }
  fab!(:mirrored_op) { Fabricate(:post, topic: mirrored_topic, post_number: 1) }
  fab!(:mirrored_comment) do
    Fabricate(:post, topic: mirrored_topic, post_number: 2, reply_to_post_number: 1)
  end

  before do
    SiteSetting.hacker_news_client_enabled = true
    mirrored_topic.custom_fields["hn_id"] = "1000"
    mirrored_topic.save_custom_fields
    mirrored_comment.custom_fields["hn_id"] = "1001"
    mirrored_comment.save_custom_fields
  end

  describe ".rewrite_markdown" do
    it "rewrites markdown links to mirrored stories and comments into relative URLs" do
      input =
        "See [https://news.ycombinator.com/item?id=1000](https://news.ycombinator.com/item?id=1000) " \
          "and [this reply](https://news.ycombinator.com/item?id=1001)."

      result = described_class.rewrite_markdown(input)

      expect(result).to eq(
        "See [#{mirrored_topic.relative_url}](#{mirrored_topic.relative_url}) " \
          "and [this reply](#{mirrored_topic.relative_url(mirrored_comment.post_number)}).",
      )
    end

    it "rewrites bare URLs and angle-bracket autolinks while preserving trailing punctuation" do
      input =
        "Bare: https://news.ycombinator.com/item?id=1000. " \
          "Parens: (http://news.ycombinator.com/item?id=1001), " \
          "Auto: <https://news.ycombinator.com/item?id=1000>."

      result = described_class.rewrite_markdown(input)

      story_url = mirrored_topic.relative_url
      comment_url = mirrored_topic.relative_url(mirrored_comment.post_number)
      expect(result).to eq(
        "Bare: [#{story_url}](#{story_url}). " \
          "Parens: ([#{comment_url}](#{comment_url})), " \
          "Auto: [#{story_url}](#{story_url}).",
      )
    end

    it "prefers numeric #fragment comment IDs and falls back to the ?id= story" do
      input =
        "Comment fragment: [https://news.ycombinator.com/item?id=1000#1001](https://news.ycombinator.com/item?id=1000#1001) " \
          "Unknown fragment: [https://news.ycombinator.com/item?id=1000#9999](https://news.ycombinator.com/item?id=1000#9999)"

      result = described_class.rewrite_markdown(input)

      expect(result).to include(
        "Comment fragment: [#{mirrored_topic.relative_url(mirrored_comment.post_number)}]" \
          "(#{mirrored_topic.relative_url(mirrored_comment.post_number)})",
      )
      expect(result).to include(
        "Unknown fragment: [#{mirrored_topic.relative_url}](#{mirrored_topic.relative_url})",
      )
    end

    it "replaces HN-truncated URL labels but keeps labels with extra text" do
      input =
        "[https://news.ycombinator.com/item?id=1000...](https://news.ycombinator.com/item?id=1000) " \
          "[https://news.ycombinator.com/item?id=1000 (prior thread)](https://news.ycombinator.com/item?id=1000)"

      result = described_class.rewrite_markdown(input)
      story_url = mirrored_topic.relative_url

      expect(result).to eq(
        "[#{story_url}](#{story_url}) " \
          "[https://news.ycombinator.com/item?id=1000 (prior thread)](#{story_url})",
      )
    end

    it "leaves unmirrored HN items, non-item HN URLs, and other hosts untouched" do
      input =
        "Unknown: https://news.ycombinator.com/item?id=999999 " \
          "User: https://news.ycombinator.com/user?id=1000 " \
          "Other: https://evil-news.ycombinator.com/item?id=1000"

      expect(described_class.rewrite_markdown(input)).to eq(input)
    end

    it "does not rewrite links inside inline code or fenced code blocks" do
      input = <<~MD
        Inline `https://news.ycombinator.com/item?id=1000` stays.

        ```
        curl https://news.ycombinator.com/item?id=1000
        ```

        Outside https://news.ycombinator.com/item?id=1000 rewrites.
      MD

      result = described_class.rewrite_markdown(input)
      story_url = mirrored_topic.relative_url

      expect(result).to include("Inline `https://news.ycombinator.com/item?id=1000` stays.")
      expect(result).to include("curl https://news.ycombinator.com/item?id=1000")
      expect(result).to include("Outside [#{story_url}](#{story_url}) rewrites.")
    end

    it "ignores soft-deleted mirrored posts and unlisted topics" do
      PostDestroyer.new(Discourse.system_user, mirrored_comment, context: "test").destroy
      unlisted = Fabricate(:topic, visible: false)
      unlisted.custom_fields["hn_id"] = "2000"
      unlisted.save_custom_fields

      input =
        "Trashed: https://news.ycombinator.com/item?id=1001 " \
          "Unlisted: https://news.ycombinator.com/item?id=2000"

      expect(described_class.rewrite_markdown(input)).to eq(input)
    end

    it "issues zero SQL queries when markdown has no HN item URLs" do
      queries = track_sql_queries { described_class.rewrite_markdown("Just a regular comment.") }
      expect(queries).to be_empty
    end

    it "batches multiple HN lookups and reuses the optional hit cache" do
      cache = {}
      input =
        "https://news.ycombinator.com/item?id=1000 and https://news.ycombinator.com/item?id=1001"

      first_queries = track_sql_queries { described_class.rewrite_markdown(input, cache: cache) }
      expect(
        first_queries.count do |q|
          q.include?("topic_custom_fields") || q.include?("post_custom_fields")
        end,
      ).to eq(2)

      second_queries = track_sql_queries { described_class.rewrite_markdown(input, cache: cache) }
      expect(second_queries).to be_empty
    end
  end

  describe ".rewrite_cooked! (post-processing hook)" do
    it "rewrites HN links in user-created posts during CookedPostProcessor" do
      other_topic = Fabricate(:topic)
      post =
        Fabricate(
          :post,
          topic: other_topic,
          raw: "Look at [this HN reply](https://news.ycombinator.com/item?id=1001)",
        )

      cpp = CookedPostProcessor.new(post)
      cpp.post_process(new_post: true)

      doc = Nokogiri::HTML5.fragment(cpp.html)
      link = doc.at_css("a")
      expect(link["href"]).to eq(mirrored_topic.relative_url(mirrored_comment.post_number))
      expect(link.text).to eq("this HN reply")
      expect(link["rel"]).to be_nil
      expect(link["target"]).to be_nil
    end

    it "preserves the OP's Discuss on Hacker News footer pointing to its own story" do
      mirrored_op.update_column(
        :raw,
        "Read the linked article.\n\n---\n[Discuss on Hacker News](https://news.ycombinator.com/item?id=1000)",
      )

      cpp = CookedPostProcessor.new(mirrored_op)
      cpp.post_process(new_post: true)

      doc = Nokogiri::HTML5.fragment(cpp.html)
      link = doc.at_css("a")
      expect(link["href"]).to eq("https://news.ycombinator.com/item?id=1000")
      expect(link.text).to eq("Discuss on Hacker News")
    end
  end
end
