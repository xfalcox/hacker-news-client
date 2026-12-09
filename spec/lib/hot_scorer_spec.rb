# frozen_string_literal: true

RSpec.describe ::HackerNewsClient::HotScorer do
  fab!(:topic_a, :topic)
  fab!(:topic_b, :topic)
  fab!(:topic_c, :topic)

  before do
    topic_a.custom_fields["hn_id"] = "100"
    topic_a.save_custom_fields
    topic_b.custom_fields["hn_id"] = "200"
    topic_b.save_custom_fields
    topic_c.custom_fields["hn_id"] = "300"
    topic_c.save_custom_fields
  end

  describe ".apply!" do
    it "writes descending hot scores in HN rank order" do
      described_class.apply!([200, 100, 300])

      score_a = TopicHotScore.find_by(topic_id: topic_a.id).score
      score_b = TopicHotScore.find_by(topic_id: topic_b.id).score
      score_c = TopicHotScore.find_by(topic_id: topic_c.id).score

      expect(score_b).to be > score_a
      expect(score_a).to be > score_c
      expect(score_b).to eq(described_class::BASE_SCORE)
      expect(score_a).to eq(described_class::BASE_SCORE - 1)
      expect(score_c).to eq(described_class::BASE_SCORE - 2)
    end

    it "updates an existing topic_hot_scores row in place" do
      TopicHotScore.create!(topic_id: topic_a.id, score: 42.0)

      expect { described_class.apply!([100]) }.not_to change { TopicHotScore.count }

      expect(TopicHotScore.find_by(topic_id: topic_a.id).score).to eq(described_class::BASE_SCORE)
    end

    it "zeros previously-scored topics from any rank that fall off the list" do
      TopicHotScore.create!(topic_id: topic_a.id, score: described_class::BASE_SCORE)
      TopicHotScore.create!(topic_id: topic_c.id, score: described_class::BASE_SCORE - 5)

      described_class.apply!([200])

      expect(TopicHotScore.find_by(topic_id: topic_a.id).score).to eq(0)
      expect(TopicHotScore.find_by(topic_id: topic_c.id).score).to eq(0)
      expect(TopicHotScore.find_by(topic_id: topic_b.id).score).to eq(described_class::BASE_SCORE)
    end

    it "skips cache rebuild and row updates when scores have not changed" do
      described_class.apply!([200, 100, 300])
      original_updated_at = TopicHotScore.find_by(topic_id: topic_a.id).updated_at

      allow(TopicHotScore).to receive(:recreate_hottest_topic_ids_cache)
      freeze_time(1.minute.from_now) { described_class.apply!([200, 100, 300]) }

      expect(TopicHotScore).not_to have_received(:recreate_hottest_topic_ids_cache)
      expect(TopicHotScore.find_by(topic_id: topic_a.id).updated_at).to eq_time(original_updated_at)
    end

    it "reuses a preloaded hn_id_to_topic_id mapping without querying topic_custom_fields" do
      mapping = { "100" => topic_a.id, "200" => topic_b.id }

      queries = track_sql_queries { described_class.apply!([200, 100], hn_id_to_topic_id: mapping) }

      expect(queries.select { |q| q.include?("topic_custom_fields") }).to be_empty
      expect(TopicHotScore.find_by(topic_id: topic_b.id).score).to eq(described_class::BASE_SCORE)
      expect(TopicHotScore.find_by(topic_id: topic_a.id).score).to eq(
        described_class::BASE_SCORE - 1,
      )
    end

    it "leaves topics with non-HN scores alone" do
      non_hn_topic = Fabricate(:topic)
      TopicHotScore.create!(topic_id: non_hn_topic.id, score: 5.0)

      described_class.apply!([100])

      expect(TopicHotScore.find_by(topic_id: non_hn_topic.id).score).to eq(5.0)
    end

    it "is a no-op for empty input" do
      expect { described_class.apply!([]) }.not_to raise_error
      expect(TopicHotScore.count).to eq(0)
    end

    it "skips hn_ids without an imported topic" do
      described_class.apply!([100, 999_999_999])
      expect(TopicHotScore.find_by(topic_id: topic_a.id).score).to eq(described_class::BASE_SCORE)
      expect(TopicHotScore.count).to eq(1)
    end
  end

  describe "ranked-id cache" do
    it "round-trips through Redis" do
      described_class.remember_ranked([1, 2, 3])
      expect(described_class.cached_ranked_ids).to eq([1, 2, 3])
    end

    it "returns an empty array when nothing is cached" do
      expect(described_class.cached_ranked_ids).to eq([])
    end
  end
end
