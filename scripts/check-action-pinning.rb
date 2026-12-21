#!/usr/bin/env ruby
# frozen_string_literal: true

# Checks that every action referenced by a workflow is pinned to a full
# commit SHA, as this repository does everywhere else (#135). Run from the
# repository root: ruby scripts/check-action-pinning.rb
#
# Local references (uses: ./...) are first-party and allowed. Docker-based
# actions are not used in this repository; if one is ever added, pin it by
# digest and extend this check.

require 'yaml'

# A reference pinned to a full commit SHA: owner/repo, then an optional path
# (an external reusable workflow carries .github/workflows/file.yml, which
# GitHub allows with several segments), then @<40 hex>.
PINNED = %r{\A[\w.-]+/[\w.-]+(/[\w.-]+)*@[0-9a-f]{40}\z}

def fail!(message)
  abort "Action pinning: #{message}"
end

# Returns the `uses:` values of the workflow's jobs (reusable-workflow calls)
# and of every step, as [location, value] pairs.
def uses_entries(config, workflow)
  jobs = config['jobs']
  fail!("#{workflow} has no jobs") unless jobs.is_a?(Hash)

  jobs.flat_map do |job_id, job|
    fail!("#{workflow}: job #{job_id} is not a mapping") unless job.is_a?(Hash)

    entries = []
    entries << ["job #{job_id}", job['uses']] if job.key?('uses')
    steps = job['steps'] || []
    fail!("#{workflow}: job #{job_id} has non-array steps") unless steps.is_a?(Array)

    steps.each_with_index do |step, index|
      fail!("#{workflow}: job #{job_id} step #{index} is not a mapping") unless step.is_a?(Hash)

      entries << ["job #{job_id}, step #{index}", step['uses']] if step.key?('uses')
    end
    entries
  end
end

# Returns the failure message for one uses: value, or nil when acceptable.
def failure_message(workflow, location, value)
  unless value.is_a?(String)
    return "#{workflow} (#{location}): uses is not a string (#{value.inspect})"
  end
  return nil if value.start_with?('./', '../') # A local, first-party reference.
  return nil if value.match?(PINNED)

  "#{workflow} (#{location}): #{value} is not pinned to a full commit SHA"
end

def uses_failures(config, workflow)
  uses_entries(config, workflow).map do |location, value|
    failure_message(workflow, location, value)
  end.compact
end

# Self-test fixtures: [description, workflow config, expected failure count].
# They cover the job-level and step-level paths, including an external
# reusable-workflow call, which GitHub allows with several path segments
# (owner/repo/.github/workflows/file.yml) (#135 review).
FIXTURES = [
  ['SHA-pinned job-level reusable-workflow call passes',
   { 'jobs' => { 'call' => { 'uses' => 'example-org/example-repo/.github/workflows/ci.yml@ea165f8d65b6e75b540449e92b4886f43607fa02' } } },
   0],
  ['The same call pinned by tag fails',
   { 'jobs' => { 'call' => { 'uses' => 'example-org/example-repo/.github/workflows/ci.yml@v1' } } },
   1],
  ['SHA-pinned step-level action passes',
   { 'jobs' => { 'build' => { 'steps' => [{ 'uses' => 'actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02' }] } } },
   0],
  ['Tag-pinned step-level action fails',
   { 'jobs' => { 'build' => { 'steps' => [{ 'uses' => 'actions/upload-artifact@v4' }] } } },
   1],
  ['Local reusable-workflow call passes',
   { 'jobs' => { 'call' => { 'uses' => './.github/workflows/ci-platform.yml' } } },
   0],
].freeze

FIXTURES.each do |description, config, expected|
  actual = uses_failures(config, 'self-test').length
  next if actual == expected

  abort "Action pinning: self-test failed: #{description} (expected #{expected} failures, got #{actual})"
end

failures = []
workflows = Dir.glob('.github/workflows/*.{yml,yaml}').sort
fail!('no workflow files found') if workflows.empty?

checked = 0
workflows.each do |workflow|
  config = YAML.load_file(workflow)
  fail!("#{workflow} is not a mapping") unless config.is_a?(Hash)

  checked += uses_entries(config, workflow).length
  failures.concat(uses_failures(config, workflow))
end

abort failures.map { |failure| "FAIL: #{failure}" }.join("\n") unless failures.empty?

puts "OK: #{workflows.length} workflows, #{checked} uses entries, all pinned or local"
