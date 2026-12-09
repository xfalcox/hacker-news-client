# frozen_string_literal: true

RSpec.describe ::HackerNewsClient::NestedTopicsControllerExtension, type: :request do
  fab!(:topic)
  fab!(:op) { Fabricate(:post, topic: topic, post_number: 1) }
  fab!(:reply) { Fabricate(:post, topic: topic, reply_to_post_number: 1) }

  before do
    SiteSetting.hacker_news_client_enabled = true
    SiteSetting.nested_replies_enabled = true
    NestedTopic.find_or_create_by!(topic: topic)
  end

  it "avoids querying topic_custom_fields when nested_replies_default_sort is already hn_rank" do
    SiteSetting.nested_replies_default_sort = ::HackerNewsClient::Sort::HN_RANK

    queries = track_sql_queries { get "/n/#{topic.slug}/#{topic.id}/children/1.json" }

    expect(response.status).to eq(200)
    tcf_queries = queries.select { |q| q.include?("topic_custom_fields") }
    expect(tcf_queries).to be_empty
  end

  it "defaults HN topics to hn_rank via an existence check when global default is different" do
    SiteSetting.nested_replies_default_sort = "top"
    topic.custom_fields["hn_id"] = "12345"
    topic.save_custom_fields

    queries = track_sql_queries { get "/n/#{topic.slug}/#{topic.id}.json" }

    expect(response.status).to eq(200)
    expect(response.parsed_body["sort"]).to eq(::HackerNewsClient::Sort::HN_RANK)
    tcf_queries = queries.select { |q| q.include?("topic_custom_fields") }
    expect(tcf_queries.any? { |q| q.include?("SELECT 1 AS one") }).to eq(true)
  end

  it "uses the global default for non-HN topics when nested_replies_default_sort is not hn_rank" do
    SiteSetting.nested_replies_default_sort = "top"

    get "/n/#{topic.slug}/#{topic.id}.json"

    expect(response.status).to eq(200)
    expect(response.parsed_body["sort"]).to eq("top")
  end

  it "honors an explicit sort parameter without querying topic_custom_fields" do
    SiteSetting.nested_replies_default_sort = "top"
    topic.custom_fields["hn_id"] = "12345"
    topic.save_custom_fields

    queries = track_sql_queries { get "/n/#{topic.slug}/#{topic.id}/children/1.json?sort=new" }

    expect(response.status).to eq(200)
    tcf_queries = queries.select { |q| q.include?("topic_custom_fields") }
    expect(tcf_queries).to be_empty
  end
end
