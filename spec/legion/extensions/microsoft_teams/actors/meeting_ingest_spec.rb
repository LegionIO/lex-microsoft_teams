# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/microsoft_teams/actors/meeting_ingest'

RSpec.describe Legion::Extensions::MicrosoftTeams::Actor::MeetingIngest do
  let(:actor) { described_class.allocate }
  let(:now) { Time.utc(2026, 10, 31, 12) }
  let(:token_manager) { double('token_manager', load_token: 'delegated-token') }

  before do
    stub_const('Legion::Extensions::Identity::Entra::Helpers::TokenManager', token_manager)
    allow(Time).to receive(:now).and_return(now)
  end

  it 'defers later ticks when the ingestion runner reports Graph throttling' do
    attempts = 0
    allow(Faraday).to receive(:new) do
      attempts += 1
      raise Legion::Extensions::MicrosoftTeams::Errors::Throttled.new(status: 429, retry_after: 47)
    end

    expect(actor.manual).to include(success: false, partial: true, throttled: true, retry_after: 47)
    expect(actor.throttled_until).to eq(now + 47)
    expect(actor.manual).to be_nil
    expect(attempts).to eq(1)
  end

  it 'uses the fallback deferral when Graph provides no retry interval' do
    allow(Faraday).to receive(:new).and_raise(Legion::Extensions::MicrosoftTeams::Errors::Throttled.new(status: 429))

    expect(actor.manual).to include(success: false, throttled: true, retry_after: nil)
    expect(actor.throttled_until).to eq(now + Legion::Extensions::MicrosoftTeams::Helpers::ThrottleAware::DEFAULT_DEFERRAL)
  end

  it 'does not fall back to another credential when the scheduled reader has no token' do
    allow(token_manager).to receive(:load_token).and_return(nil)
    expect(Faraday).not_to receive(:new)

    expect(actor.manual).to include(success: false, error: 'token_unavailable')
  end
end
