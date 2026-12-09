# frozen_string_literal: true

RSpec.describe ::Jobs::HackerNewsClient::SyncItem do
  before { SiteSetting.hacker_news_client_enabled = true }

  it "runs on the low queue" do
    expect(described_class.sidekiq_options["queue"]).to eq("low")
  end

  it "forwards the optional rank argument to ItemSyncer" do
    item = { "id" => 123, "type" => "comment", "text" => "<p>hello</p>" }
    firebase = instance_double(::HackerNewsClient::FirebaseClient, item: item)
    syncer = instance_spy(::HackerNewsClient::ItemSyncer)

    allow(::HackerNewsClient::FirebaseClient).to receive(:new).and_return(firebase)
    allow(::HackerNewsClient::ItemSyncer).to receive(:new).with(
      item,
      firebase: firebase,
      rank: 4,
    ).and_return(syncer)

    described_class.new.execute(hn_id: 123, rank: 4)

    expect(syncer).to have_received(:sync!)
  end
end
