# frozen_string_literal: true

module ::Jobs
  module HackerNewsClient
    class RefreshTopStories < ::Jobs::Scheduled
      every 1.minute
      cluster_concurrency 1

      def execute(_args)
        return unless SiteSetting.hacker_news_client_enabled

        firebase = ::HackerNewsClient::FirebaseClient.new
        limit = SiteSetting.hacker_news_client_top_stories_count
        ids = firebase.top_stories.first(limit)

        existing_by_hn_id =
          if ids.empty?
            {}
          else
            TopicCustomField
              .joins(:topic)
              .where(name: "hn_id", value: ids.map(&:to_s))
              .pluck(:value, :topic_id)
              .to_h
          end

        enqueued_count = 0
        ids.each do |hn_id|
          next if existing_by_hn_id.key?(hn_id.to_s)
          ::Jobs.enqueue(::Jobs::HackerNewsClient::ImportStory, hn_id: hn_id)
          enqueued_count += 1
        end
        if enqueued_count > 0
          Rails.logger.info(
            "HackerNewsClient: refreshed top stories fetched=#{ids.length} enqueued=#{enqueued_count}",
          )
        end

        ::HackerNewsClient::HotScorer.remember_ranked(ids)
        ::HackerNewsClient::HotScorer.apply!(ids, hn_id_to_topic_id: existing_by_hn_id)
      end
    end
  end
end
