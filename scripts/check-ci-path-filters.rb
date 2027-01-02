#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that the CI workflows encode the path-filter rules from issues #4 and
# #160: every workflow triggers only on the paths its jobs read, and the
# tooling-only updates of #160 schedule no macOS work. Run from the repository
# root: ruby scripts/check-ci-path-filters.rb

require 'yaml'

PLATFORMS = %w[spec js apple android windows linux conformance].freeze
CALLERS = PLATFORMS.map { |platform| ".github/workflows/ci-#{platform}.yml" }.freeze
SHARED_WORKFLOW = '.github/workflows/ci-platform.yml'
# The Apple conformance runners (#33) live in their own workflow, not a caller
# of ci-platform.yml, with paths narrowed to what the macOS jobs read (#160).
APPLE_CONFORMANCE_WORKFLOW = '.github/workflows/ci-apple-conformance.yml'
APPLE_CONFORMANCE = 'apple-conformance'
ALL_WORKFLOWS = (PLATFORMS + [APPLE_CONFORMANCE]).freeze

FIXTURES = {
  'docs/README.md' => [],
  'apple/Sources/SlimBridge/SlimBridge.swift' => %w[apple apple-conformance conformance],
  'apple/Sources/SlimBridge/Resources/slimbridge.js' => %w[apple apple-conformance conformance js],
  'android/slimbridge/src/main/assets/slimbridge/slimbridge.js' => %w[android conformance js],
  'windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js' => %w[conformance js windows],
  'linux/src/resources/slimbridge.js' => %w[conformance js linux],
  'Package.swift' => %w[apple apple-conformance conformance],
  # The Apple jobs read no spec/ file except the examples BridgeCoreTests
  # runs through the adapter (#160), so a protocol change triggers every
  # platform job except the Apple builds.
  'spec/protocol.md' => %w[android conformance js linux spec windows],
  'spec/examples/valid/request-js-to-native.json' => PLATFORMS,
  # Tooling-only updates (#160): a pip bump for the spec validator schedules
  # no macOS work.
  'spec/tools/requirements.txt' => %w[android conformance js linux spec windows],
  'js/src/index.ts' => %w[android conformance js linux spec windows],
  # An npm dependency bump reaches the Apple jobs only through the shim copy
  # under apple/ that it regenerates (#160).
  'js/package-lock.json' => %w[android conformance js linux spec windows],
  'conformance/tests/suite.md' => %w[conformance],
  'conformance/cases/size/nesting-at-limit.json' => %w[apple-conformance conformance],
  'conformance/runner/runner.js' => %w[apple-conformance conformance],
  # The report tools are platform-independent Python (#160): the android job
  # in ci-conformance.yml validates them on every change, and no macOS job
  # runs for them.
  'conformance/tools/requirements.txt' => %w[conformance],
  'conformance/tools/validate_report.py' => %w[conformance],
  'conformance/schema/result.schema.json' => %w[conformance],
  'examples/apple/ExampleApp.xcodeproj/project.pbxproj' => %w[apple],
  # The Windows example app builds the adapter through a project reference,
  # so only the windows caller triggers on it.
  'examples/windows/ExampleApp.csproj' => %w[windows],
  # The Linux build compiles the example into the slimbridge-example target
  # (linux/meson.build), so only the linux caller may trigger on it (#299).
  'examples/linux/main.c' => %w[linux],
  'scripts/run-android-conformance.sh' => %w[conformance],
  # The Windows publish dry-run reads the PDB verification script.
  'scripts/verify-sourcelink.cs' => %w[windows],
  # The apple, linux, and windows (C++) jobs check the public API listings
  # with it (#58, #364).
  'scripts/api_listing.py' => %w[apple linux windows],
  # The apple lane's documentation coverage check reads it (#239).
  'scripts/doc_comments.py' => %w[apple],
  # The Android and Windows publish dry-runs compare the packed license with
  # the root LICENSE (#241).
  'LICENSE' => %w[android windows],
  # A Codecov config change runs the two coverage uploads (#201), so the PR
  # shows its effect.
  'codecov.yml' => %w[apple js],
  SHARED_WORKFLOW => PLATFORMS,
  APPLE_CONFORMANCE_WORKFLOW => [APPLE_CONFORMANCE],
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

  required = ["#{platform}/**", SHARED_WORKFLOW, workflow]
  if platform == 'apple'
    # The Apple jobs read no js/ file (the shim reaches the package only as
    # the generated copy under apple/Sources/SlimBridge/, which check:shim
    # keeps fresh) and no spec/ file except the examples the unit tests read
    # (#160).
    required << 'spec/examples/**'
  else
    required += ['spec/**', 'js/**']
  end
  # The Apple conformance runner (#33) runs in ci-conformance.yml.
  required += ['apple/**', 'Package.swift'] if platform == 'conformance'
  # The Android conformance runner (#38) runs there too.
  required += ['android/**'] if platform == 'conformance'
  # The Windows conformance runner (#45) runs there too.
  required += ['windows/**'] if platform == 'conformance'
  # The Linux conformance runner (#51) runs there too.
  required += ['linux/**'] if platform == 'conformance'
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

# The Apple conformance workflow (#160): the patterns the macOS jobs read are
# required; the patterns a tooling-only change must not trigger are forbidden
# from this side too, and the fixtures below check the same from the file side.
push_paths, pull_request_paths = path_lists(APPLE_CONFORMANCE_WORKFLOW)
failures << "#{APPLE_CONFORMANCE_WORKFLOW}: push.paths and pull_request.paths differ" unless push_paths == pull_request_paths

required = ['apple/**', 'Package.swift', 'conformance/cases/**', 'conformance/runner/**', APPLE_CONFORMANCE_WORKFLOW]
required.each do |pattern|
  failures << "#{APPLE_CONFORMANCE_WORKFLOW}: missing #{pattern}" unless push_paths.include?(pattern)
end
forbidden = %w[spec/** js/** conformance/** conformance/tools/** conformance/schema/** conformance/examples/**]
forbidden.each do |pattern|
  failures << "#{APPLE_CONFORMANCE_WORKFLOW}: #{pattern} must not trigger the Apple conformance jobs" if push_paths.include?(pattern)
end
if push_paths.any? { |pattern| pattern == '**' || pattern.start_with?('docs/') }
  failures << "#{APPLE_CONFORMANCE_WORKFLOW}: docs or catch-all paths must not trigger the Apple conformance jobs"
end

workflows[APPLE_CONFORMANCE] = push_paths

FIXTURES.each do |file, expected|
  actual = ALL_WORKFLOWS.select do |workflow|
    workflows[workflow].any? { |pattern| matches?(pattern, file) }
  end.sort
  next if actual == expected.sort

  failures << "#{file}: expected #{expected.sort.inspect}, triggered #{actual.inspect}"
end

abort failures.map { |failure| "FAIL: #{failure}" }.join("\n") unless failures.empty?

puts "OK: #{ALL_WORKFLOWS.length} CI workflows and #{FIXTURES.length} path fixtures"
