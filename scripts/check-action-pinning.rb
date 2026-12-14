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

PINNED = %r{\A[\w.-]+/[\w.-]+(/[\w.-]+)?@[0-9a-f]{40}\z}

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

failures = []
workflows = Dir.glob('.github/workflows/*.{yml,yaml}').sort
fail!('no workflow files found') if workflows.empty?

checked = 0
workflows.each do |workflow|
  config = YAML.load_file(workflow)
  fail!("#{workflow} is not a mapping") unless config.is_a?(Hash)

  uses_entries(config, workflow).each do |location, value|
    checked += 1
    if !value.is_a?(String)
      failures << "#{workflow} (#{location}): uses is not a string (#{value.inspect})"
    elsif value.start_with?('./', '../')
      next # A local, first-party reference.
    elsif !value.match?(PINNED)
      failures << "#{workflow} (#{location}): #{value} is not pinned to a full commit SHA"
    end
  end
end

abort failures.map { |failure| "FAIL: #{failure}" }.join("\n") unless failures.empty?

puts "OK: #{workflows.length} workflows, #{checked} uses entries, all pinned or local"