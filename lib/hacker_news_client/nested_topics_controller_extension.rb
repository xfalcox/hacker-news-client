# frozen_string_literal: true

module ::HackerNewsClient
  module NestedTopicsControllerExtension
    private

    def validated_sort
      sort = params[:sort].to_s.downcase
      return sort if ::NestedReplies::Sort.valid?(sort)

      default_sort = SiteSetting.nested_replies_default_sort
      return default_sort if default_sort == ::HackerNewsClient::Sort::HN_RANK

      if @topic && TopicCustomField.exists?(topic_id: @topic.id, name: "hn_id")
        return ::HackerNewsClient::Sort::HN_RANK
      end

      super
    end
  end
end
