# The repository's macOS runners include Ruby and Psych. Parse mappings so an
# extra grant or a step beginning with "- uses:" can't escape a line check.
require 'yaml'

kind, path = ARGV
workflow = YAML.safe_load(File.read(path))
# Psych also recognizes unquoted "on" as YAML 1.1 true.
events = workflow.fetch('on') { workflow.fetch(true) }
checkout = 'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
read = { 'contents' => 'read' }
write = { 'contents' => 'write' }
pages = { 'pages' => 'write', 'id-token' => 'write' }

case kind
when 'ci'
  abort 'unexpected CI triggers' unless events == { 'pull_request' => nil, 'push' => { 'branches' => ['main'] } }
  abort 'unexpected CI runner' unless workflow.dig('jobs', 'test-and-build', 'runs-on') == 'macos-26'
  abort 'unexpected CI concurrency' unless workflow.dig('concurrency', 'cancel-in-progress') == true
  permissions = read
  jobs = { 'test-and-build' => [read, [checkout]] }
when 'release'
  abort 'unexpected release triggers' unless events.keys.sort == %w[push workflow_dispatch] &&
    events['push'] == { 'tags' => ['v*.*.*'] }
  signed = workflow.fetch('jobs').fetch('signed-release')
  abort 'unexpected release environment' unless signed['environment'] == 'release'
  abort 'unexpected release runner' unless signed['runs-on'] == 'macos-26'
  permissions = write
  jobs = {
    'signed-release' => [write, [checkout, 'actions/upload-pages-artifact@fc324d3547104276b827a68afc52ff2a11cc49c9']],
    'deploy-appcast' => [pages, ['actions/deploy-pages@cd2ce8fcbc39b97be8ca5fce6e763baed58fa128']]
  }
else
  abort 'unknown workflow'
end

abort 'unexpected workflow permissions' unless workflow.fetch('permissions') == permissions
abort 'unexpected workflow jobs' unless workflow.fetch('jobs').keys.sort == jobs.keys.sort
jobs.each do |name, (grants, actions)|
  job = workflow['jobs'][name]
  abort "unexpected permissions for #{name}" unless job.fetch('permissions', permissions) == grants
  actual = job.fetch('steps').select { |step| step.key?('uses') }.map { |step| step['uses'] }
  abort "unexpected actions for #{name}" if job.key?('uses') || actual != actions
end
