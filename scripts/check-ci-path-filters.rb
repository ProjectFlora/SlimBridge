#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that the per-platform CI workflows encode the path-filter rules from
# issue #4. Run from the repository root: ruby scripts/check-ci-path-filters.rb

require 'yaml'

PLATFORMS = %w[spec js apple android windows linux conformance].freeze
CALLERS = PLATFORMS.map { |platform| ".github/workflows/ci-#{platform}.yml" }.freeze
SHARED_WORKFLOW = '.github/workflows/ci-platform.yml'

FIXTURES = {
  'docs/README.md' => [],
  'apple/Sources/SlimBridge/SlimBridge.swift' => %w[apple conformance],
  'apple/Sources/SlimBridge/Resources/slimbridge.js' => %w[apple conformance js],
  'android/slimbridge/src/main/assets/slimbridge/slimbridge.js' => %w[android conformance js],
  'windows/shim/slimbridge.js' => %w[js windows],
  'linux/shim/slimbridge.js' => %w[js linux],
  'Package.swift' => %w[apple conformance],
  'spec/protocol.md' => PLATFORMS,
  'js/src/index.ts' => PLATFORMS,
  'conformance/tests/suite.md' => %w[conformance],
  'scripts/run-android-conformance.sh' => %w[conformance],
  SHARED_WORKFLOW => PLATFORMS
}.freeze

def fail!(message)
  abort "CI path filters: #{message}"
end

def path_lists(workflow)
  config = YAML.load_file(workflow)
  # Psych parses the YAML 1.1 key "on" as true.
  on = config['on'] || config[true]
  fail!("#{workflow} has no on: block") unless on.is_a?(Hash)

  %w[push pull_request].map do |event|
    paths = on[event] && on[event]['paths']
    fail!("#{workflow} has no #{event}.paths") unless paths.is_a?(Array) && !paths.empty?
    paths
  end
end

# GitHub's `dir/**` pattern matches every file below `dir`. Ruby's fnmatch
# with FNM_PATHNAME does not, so handle that suffix before delegating.
def matches?(pattern, file)
  return file.start_with?("#{pattern[0...-3]}/") if pattern.end_with?('/**')

  File.fnmatch?(pattern, file, File::FNM_PATHNAME)
end

failures = []
workflows = {}

CALLERS.each do |workflow|
  platform = File.basename(workflow, '.yml').sub('ci-', '')
  push_paths, pull_request_paths = path_lists(workflow)
  failures << "#{workflow}: push.paths and pull_request.paths differ" unless push_paths == pull_request_paths

  required = ["#{platform}/**", 'spec/**', 'js/**', SHARED_WORKFLOW, workflow]
  # The Apple conformance runner (#33) runs in ci-conformance.yml.
  required += ['apple/**', 'Package.swift'] if platform == 'conformance'
  # The Android conformance runner (#38) runs there too.
  required += ['android/**'] if platform == 'conformance'
  # Its emulator script is part of that runner (#38 review).
  required << 'scripts/run-android-conformance.sh' if platform == 'conformance'
  required << 'Package.swift' if platform == 'apple'
  required.each do |pattern|
    failures << "#{workflow}: missing #{pattern}" unless push_paths.include?(pattern)
  end
  if push_paths.any? { |pattern| pattern == '**' || pattern.start_with?('docs/') }
    failures << "#{workflow}: docs or catch-all paths must not trigger a platform job"
  end

  workflows[platform] = push_paths
end

FIXTURES.each do |file, expected|
  actual = PLATFORMS.select do |platform|
    workflows[platform].any? { |pattern| matches?(pattern, file) }
  end.sort
  next if actual == expected.sort

  failures << "#{file}: expected #{expected.sort.inspect}, triggered #{actual.inspect}"
end

abort failures.map { |failure| "FAIL: #{failure}" }.join("\n") unless failures.empty?

puts "OK: #{CALLERS.length} platform workflows and #{FIXTURES.length} path fixtures"
