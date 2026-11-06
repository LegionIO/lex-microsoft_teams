# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceParticipant < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_participants])
          end
        end
      end
    end
  end
end
