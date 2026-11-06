# frozen_string_literal: true

require 'spec_helper'

# Stub PreferenceProfile if lex-mesh not loaded
unless defined?(Legion::Extensions::Mesh::Helpers::PreferenceProfile)
  module Legion
    module Extensions
      module Mesh
        module Helpers
          module PreferenceProfile
            module_function

            def resolve(**)
              { verbosity: :normal, tone: :professional, format: :structured,
                technical_depth: :moderate, personality: nil, custom: {},
                sources: [:defaults], resolved_at: Time.now }
            end

            def preference_instructions(**)
              nil
            end
          end
        end
      end
    end
  end
end

RSpec.describe Legion::Extensions::MicrosoftTeams::Helpers::PromptResolver do
  let(:resolver) { Object.new.extend(described_class) }
  let(:base_settings) do
    {
      bot: {
        system_prompt: 'You are a helpful assistant.',
        direct:        { system_prompt: nil },
        observe:       {
          system_prompt: 'Extract action items. Return structured JSON.'
        }
      }
    }
  end

  before do
    allow(resolver).to receive(:teams_settings).and_return(base_settings)
  end

  describe '#resolve_prompt' do
    it 'returns base prompt when mode has no override' do
      expect(resolver.resolve_prompt(mode: :direct))
        .to eq('You are a helpful assistant.')
    end

    it 'returns mode prompt when set' do
      expect(resolver.resolve_prompt(mode: :observe))
        .to eq('Extract action items. Return structured JSON.')
    end
  end

  describe '#resolve_llm_config' do
    let(:base_settings) do
      {
        bot: {
          llm: { model: nil, intent: { capability: :moderate } }
        }
      }
    end

    it 'returns the configured model capability' do
      config = resolver.resolve_llm_config
      expect(config[:intent]).to eq({ capability: :moderate })
    end
  end

  # H4 migration deferral: Teams calls Legion::LLM.chat directly (Bot#llm_respond), bypassing
  # the executor and advisory pipeline. The channel-local preference injection in
  # preference_instructions_for MUST stay until OP3 routes Teams through the executor so the
  # advisory path can serve partner_model slots.  Removing it now would silently drop preference
  # context from every bot response.
  #
  # Verification: stub a Teams-channel request, confirm preference content appears in the prompt.
  # If the advisory path ever serves Teams, this block becomes the removal acceptance test.
  describe '#resolve_prompt H4 preference injection (deferred pending OP3)' do
    it 'local injection is still present: preference content appears in resolved prompt' do
      profile_mod = Legion::Extensions::Mesh::Helpers::PreferenceProfile
      allow(profile_mod).to receive(:resolve).and_return(
        { verbosity: :concise, tone: :formal, format: :structured,
          technical_depth: :moderate, sources: [:explicit], resolved_at: Time.now }
      )
      allow(profile_mod).to receive(:preference_instructions).and_return(
        'Keep responses brief. Use formal language.'
      )

      prompt = resolver.resolve_prompt(mode: :direct, owner_id: 'u1')
      expect(prompt).to include('brief')
      expect(prompt).to include('formal')
    end
  end

  describe '#resolve_prompt with preferences' do
    it 'handles PreferenceProfile errors gracefully' do
      profile_mod = Legion::Extensions::Mesh::Helpers::PreferenceProfile
      allow(profile_mod).to receive(:resolve).and_raise(StandardError, 'boom')

      prompt = resolver.resolve_prompt(mode: :direct, owner_id: 'user1')
      expect(prompt).to eq('You are a helpful assistant.')
    end
  end
end
