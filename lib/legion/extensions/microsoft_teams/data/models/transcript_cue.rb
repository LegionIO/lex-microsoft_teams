# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class TranscriptCue < Sequel::Model(Legion::Data::Connection.sequel[:teams_transcript_cues])
          end
        end
      end
    end
  end
end
