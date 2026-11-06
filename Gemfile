# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

if File.exist?(File.expand_path('../../extensions-identity/lex-identity-entra', __dir__))
  gem 'lex-identity-entra', path: '../../extensions-identity/lex-identity-entra'
end

group :test do
  gem 'rake'
  gem 'rspec'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.86'
  gem 'rubocop-legion', '~> 0.1.11'
  gem 'simplecov'
end
