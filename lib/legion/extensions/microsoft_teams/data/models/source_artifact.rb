# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceArtifact < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_artifacts])
          end
        end
      end
    end
  end
end
