# frozen_string_literal: true

module ::HackerNewsClient
  class ItemSyncer
    SKIPPED_KEY_PREFIX = "hacker_news_client:skipped_item:"
    DELETED_SKIP_TTL = 7.days
    DEAD_OR_BLANK_SKIP_TTL = 6.hours

    def self.mark_skipped!(hn_id, ttl:)
      return if hn_id.blank?
      Discourse.redis.set("#{SKIPPED_KEY_PREFIX}#{hn_id}", "1", ex: ttl.to_i)
    end

    def self.skipped_ids(hn_ids)
      ids = Array(hn_ids).map(&:to_s).uniq
      return Set.new if ids.empty?

      keys = ids.map { |id| "#{SKIPPED_KEY_PREFIX}#{id}" }
      values = Discourse.redis.mget(*keys)
      skipped = Set.new
      ids.each_with_index { |id, idx| skipped << id if values[idx].present? }
      skipped
    end

    def initialize(item, firebase: FirebaseClient.new, rank: nil)
      @item = item
      @firebase = firebase
      @rank = rank
    end

    def sync!
      return nil unless @item
      hn_id = @item["id"]
      return nil unless hn_id

      if @item["deleted"] || @item["dead"]
        ttl = @item["deleted"] ? DELETED_SKIP_TTL : DEAD_OR_BLANK_SKIP_TTL
        soft_delete(hn_id, skip_ttl: ttl)
        return nil
      end

      case @item["type"]
      when "story"
        sync_story_kids
      when "comment"
        sync_comment
      end
    end

    private

    def soft_delete(hn_id, skip_ttl:)
      post = Lookup.post_for(hn_id)
      unless post
        self.class.mark_skipped!(hn_id, ttl: skip_ttl)
        return
      end
      return if post.trashed?

      PostDestroyer.new(Discourse.system_user, post, context: "Hacker News item deleted").destroy
      Rails.logger.info("HackerNewsClient: soft-deleted post_id=#{post.id} for HN #{hn_id}")
    end

    def sync_story_kids
      hn_id = @item["id"]
      topic = Lookup.topic_for(hn_id)
      return unless topic

      enqueue_unseen_kids(@item["kids"])
    end

    def sync_comment
      hn_id = @item["id"]
      post = Lookup.post_for(hn_id)
      if post&.trashed?
        Rails.logger.debug("HackerNewsClient: skipped trashed post for live HN #{hn_id}")
        return
      end

      post ? update_existing(post) : create_new

      enqueue_unseen_kids(@item["kids"])
    end

    def update_existing(post)
      raw = LinkRewriter.rewrite_markdown(HtmlToMarkdown.new(@item["text"].to_s).to_markdown)
      return if raw.blank?
      return if raw.strip == post.raw.to_s.strip

      revised =
        PostRevisor.new(post).revise!(
          Discourse.system_user,
          { raw: raw, edit_reason: I18n.t("hacker_news_client.edit_reason") },
          skip_validations: true,
          bypass_bump: true,
        )
      if revised
        Rails.logger.info("HackerNewsClient: revised post_id=#{post.id} for HN #{@item["id"]}")
      end
    end

    def create_new
      hn_id = @item["id"]

      DistributedMutex.synchronize("hacker_news_client:item:#{hn_id}", validity: 5.minutes) do
        return if Lookup.post_for(hn_id)

        create_new_with_lock
      end
    end

    def create_new_with_lock
      parent_id = @item["parent"]
      unless parent_id
        Rails.logger.debug("HackerNewsClient: skipped HN #{@item["id"]} with no parent")
        return
      end

      parent_post =
        Lookup.post_for(parent_id, include_trashed: false) ||
          Lookup.topic_for(parent_id)&.first_post
      unless parent_post
        Rails.logger.debug(
          "HackerNewsClient: skipped HN #{@item["id"]}; parent #{parent_id} not imported",
        )
        return
      end

      raw = LinkRewriter.rewrite_markdown(HtmlToMarkdown.new(@item["text"].to_s).to_markdown)
      if raw.blank?
        self.class.mark_skipped!(@item["id"], ttl: DEAD_OR_BLANK_SKIP_TTL)
        Rails.logger.debug("HackerNewsClient: skipped HN #{@item["id"]} with blank text")
        return
      end

      rank = resolve_rank(parent_id)
      if rank.nil?
        Rails.logger.debug(
          "HackerNewsClient: skipped HN #{@item["id"]}; could not resolve rank under parent #{parent_id}",
        )
        return
      end

      author = UserImporter.find_or_create_for_hn(@item["by"])
      created_at = @item["time"] ? Time.at(@item["time"].to_i) : Time.now

      creator =
        PostCreator.new(
          author,
          topic_id: parent_post.topic_id,
          reply_to_post_number: parent_post.post_number,
          raw: raw,
          created_at: created_at,
          skip_validations: true,
          import_mode: true,
          custom_fields: {
            "hn_id" => @item["id"].to_s,
            "hn_rank" => rank.to_s,
          },
        )
      post = creator.create
      if creator.errors.present?
        Rails.logger.warn(
          "HackerNewsClient: failed to sync HN #{@item["id"]}: #{creator.errors.full_messages.join(", ")}",
        )
        return
      end

      # import_mode skips PostCreator's job enqueue, so trigger post-processing
      # explicitly only when the cooked body actually has a onebox candidate.
      post.trigger_post_process(new_post: true) if needs_post_process?(post)

      Rails.logger.info(
        "HackerNewsClient: created post_id=#{post.id} for HN #{@item["id"]} parent_hn_id=#{parent_id} rank=#{rank}",
      )
    end

    def resolve_rank(parent_id)
      return @rank.to_i unless @rank.nil?

      fb_parent = @firebase.item(parent_id)
      kids = fb_parent && Array(fb_parent["kids"])
      kids ? kids.index(@item["id"]) : nil
    end

    def needs_post_process?(post)
      cooked = post.cooked
      return false if cooked.blank?

      cooked.include?(Oneboxer::ONEBOX_CSS_CLASS) ||
        cooked.include?(Oneboxer::INLINE_ONEBOX_LOADING_CSS_CLASS)
    end

    def enqueue_unseen_kids(kids)
      kid_ids = Array(kids)
      return if kid_ids.empty?

      seen = PostCustomField.where(name: "hn_id", value: kid_ids.map(&:to_s)).pluck(:value).to_set

      unseen = []
      kid_ids.each_with_index do |kid_id, rank|
        next if seen.include?(kid_id.to_s)
        unseen << [kid_id, rank]
      end
      return if unseen.empty?

      skipped = self.class.skipped_ids(unseen.map(&:first))

      enqueued_count = 0
      unseen.each do |kid_id, rank|
        next if skipped.include?(kid_id.to_s)
        Jobs.enqueue(::Jobs::HackerNewsClient::SyncItem, hn_id: kid_id, rank: rank)
        enqueued_count += 1
      end
      if enqueued_count > 0
        Rails.logger.info(
          "HackerNewsClient: enqueued #{enqueued_count} unseen child sync jobs for HN #{@item["id"]}",
        )
      end
    end
  end
end
