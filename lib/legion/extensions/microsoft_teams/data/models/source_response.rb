# frozen_string_literal: true

module Legion
  module Extensions
    module MicrosoftTeams
      module Data
        module Model
          class SourceResponse < Sequel::Model(Legion::Data::Connection.sequel[:teams_source_responses])
          end
        end
      end
    end
  end
end
