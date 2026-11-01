# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceObservation < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_observations])
          end
        end
      end
    end
  end
end
