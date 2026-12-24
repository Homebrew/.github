#!/usr/bin/env ruby
# frozen_string_literal: true

require "English"
require "fileutils"
require "find"
require "json"
require "open3"
# Required when this script runs outside the Homebrew style environment.
# rubocop:disable Lint/RedundantRequireStatement
require "pathname"
# rubocop:enable Lint/RedundantRequireStatement
require "tmpdir"
require "yaml"

# This makes sense for a standalone script.
# rubocop:disable Style/TopLevelMethodDefinition
# rubocop:disable Lint/DuplicateMethods
def git(*args)
  safe_system("git", *args)
end
# rubocop:enable Lint/DuplicateMethods

def safe_system(*args)
  system(*args)
  status = $CHILD_STATUS
  abort "Failed to run command: #{args.join(" ")}" if status.nil?
  exit(status.exitstatus || 1) unless status.success?
end

# Synced repositories can update an action before its source repository does,
# so keep a target's pin wherever it is newer than the source's for the same repository.
def keep_newer_action_pins(contents, target_path)
  return contents unless target_path.file?

  # Match only active `uses:` keys, quoted or not, so commented-out pins never count.
  pin = %r{
    ^(?<key>[ \t]*(?:-[ \t]+)?uses:[ \t]+)(?<quote>["']?)
    (?<repository>[\w.-]+/[\w.-]+)(?<action>/[^@\s"']+)?@(?<sha>\h{40})\k<quote>
    (?<comment>[ \t]+\#[ \t]+)(?<version>v?\d\S*)
  }x
  version = lambda do |match|
    tag = match[:version].delete_prefix("v")
    Gem::Version.new(tag) if Gem::Version.correct?(tag)
  end

  newest_target_pins = {}
  target_path.read.scan(pin) do
    match = Regexp.last_match
    next unless (target_version = version.call(match))

    repository = match[:repository].downcase
    newest = newest_target_pins[repository]
    newest_target_pins[repository] = match if newest.nil? || target_version > version.call(newest)
  end

  contents.gsub(pin) do
    match = Regexp.last_match
    newest = newest_target_pins[match[:repository].downcase]
    source_version = version.call(match)
    next match.to_s if newest.nil? || source_version.nil? || version.call(newest) <= source_version

    "#{match[:key]}#{match[:quote]}#{match[:repository]}#{match[:action]}@#{newest[:sha]}" \
      "#{match[:quote]}#{match[:comment]}#{newest[:version]}"
  end
end

# When a person's last edit to a file landed on the checked out branch, or 0 if none has.
# Merges of the sync's own pull requests only copy edits made in the other repository, so they don't count.
def last_edited_at(repository_path, file)
  shallow, err, status = Open3.capture3("git", "-C", repository_path.to_s, "rev-parse", "--is-shallow-repository")
  raise err unless status.success?

  # A shallow clone's oldest commit looks like an edit to every file.
  abort "#{repository_path} must have its full Git history to compare edits" if shallow.chomp != "false"

  out, err, status = Open3.capture3(
    "git", "-C", repository_path.to_s, "log", "-1", "--first-parent", "--format=%ct", "--invert-grep",
    "--grep=^Synchronize shared configuration", "--grep=: update to match main configuration$", "--", file
  )
  raise err unless status.success?

  out.to_i
end
# rubocop:enable Style/TopLevelMethodDefinition

if ARGV[0].to_s.empty? || ARGV[1].to_s.empty? || ARGV[4]
  abort "Usage: #{$PROGRAM_NAME} <target_directory_path> <homebrew_repository_path> " \
        "[brewsh_repository_path] [private_repository_path]"
end

target_directory = ARGV.fetch(0)
target_directory_path = Pathname(target_directory).expand_path
repository_name = target_directory_path.basename.to_s
homebrew_repository_path = Pathname(ARGV.fetch(1)).expand_path

brewsh_repository = ARGV.fetch(2, "")
brewsh_repository_path = Pathname(brewsh_repository).expand_path unless brewsh_repository.empty?

private_repository = ARGV.fetch(3, "")
private_repository_path = Pathname(private_repository).expand_path unless private_repository.empty?

if !target_directory_path.directory? || !homebrew_repository_path.directory?
  abort "Usage: #{$PROGRAM_NAME} <target_directory_path> <homebrew_repository_path> " \
        "[brewsh_repository_path] [private_repository_path]"
end
abort "#{brewsh_repository_path} is not a directory" if brewsh_repository_path && !brewsh_repository_path.directory?
if private_repository_path && !private_repository_path.directory?
  abort "#{private_repository_path} is not a directory"
end

docs = "docs"
ruby_version = ".ruby-version"
rubocop_yaml = ".rubocop.yml"
coderabbit_config_ts = ".coderabbit.config.ts"
codeowners = ".github/CODEOWNERS"
codeowners_template = ".github/actions/sync/codeowners.template"
codeowners_header = "# This file is synced from the `.github` repository, do not modify it directly.\n"
# GitHub uses the first of these that exists and ignores the others.
codeowners_paths = [codeowners, "CODEOWNERS", "docs/CODEOWNERS"].freeze
pull_request_template = ".github/PULL_REQUEST_TEMPLATE.md"
template_sources = {
  pull_request_template               => ".github/actions/sync/pull_request.template.md",
  ".github/ISSUE_TEMPLATE/bug.yml"    => ".github/actions/sync/issue_bug.template.yml",
  ".github/ISSUE_TEMPLATE/config.yml" => ".github/actions/sync/issue_config.template.yml",
}.freeze
# GitHub reads templates from any of these locations, case-insensitively.
# It no longer reads single-file `ISSUE_TEMPLATE.md` issue templates, only `ISSUE_TEMPLATE/` directories.
existing_pull_request_template = %r{\A(?:\.github/|docs/)?pull_request_template(?:\.\w+)?(?:/|\z)}i
existing_issue_template = %r{\A(?:\.github/|docs/)?issue_template/}i
vale_ini = ".vale.ini"
dependabot_template_yaml = ".github/actions/sync/dependabot.template.yml"
dependabot_yaml = ".github/dependabot.yml"
denied_licenses_txt = ".github/denied-licenses.txt"
check_template_rb = ".github/scripts/check_template.rb"
docs_workflow_yaml = ".github/workflows/docs.yml"
actionlint_workflow_yaml = ".github/workflows/actionlint.yml"
check_issues_workflow_yaml = ".github/workflows/check-issues.yml"
check_prs_workflow_yaml = ".github/workflows/check-prs.yml"
check_workflow_yamls = [
  check_issues_workflow_yaml,
  check_prs_workflow_yaml,
].freeze
licenses_workflow_yaml = ".github/workflows/licenses.yml"
check_licenses_sh = ".github/scripts/check-licenses.sh"
license_check_paths = [
  denied_licenses_txt,
  licenses_workflow_yaml,
  check_licenses_sh,
].freeze
license_package_ecosystems = %w[bundler cargo npm pip].freeze
stale_issues_and_prs_workflow_yaml = ".github/workflows/stale-issues-and-prs.yml"
codeql_extensions_homebrew_actions_yml = ".github/codeql/extensions/homebrew-actions.yml"
shared_jekyll_paths = %w[
  bin/jekyll
  script/bootstrap
].freeze
brewsh_assets_url = "https://brew.sh"

homebrew_docs = homebrew_repository_path/docs
homebrew_ruby_version =
  (homebrew_repository_path/"Library/Homebrew/vendor/portable-ruby-version").read
  .chomp
  .sub(/_\d+$/, "")
homebrew_gemfile = (homebrew_repository_path/"Library/Homebrew/Gemfile")
homebrew_gemfile_lock = (homebrew_repository_path/"Library/Homebrew/Gemfile.lock")
homebrew_rubocop_config_yaml = YAML.load_file(
  homebrew_repository_path/"Library/#{rubocop_yaml}",
  permitted_classes: [Symbol, Regexp],
)
homebrew_rubocop_config_yaml["AllCops"]["Exclude"] << "**/vendor/**/*"
homebrew_rubocop_config = homebrew_rubocop_config_yaml.reject do |key, _|
  key.match?(%r{\Arequire|plugins|inherit_from|inherit_mode|Cask/|Formula|Homebrew|Performance/|RSpec|Sorbet/})
end.to_yaml
homebrew_docs_rubocop_config_yaml = YAML.load_file(
  homebrew_repository_path/"docs/#{rubocop_yaml}",
  permitted_classes: [Symbol, Regexp],
)
homebrew_docs_rubocop_config = homebrew_docs_rubocop_config_yaml.reject do |key, _|
  key.match?(%r{\AFormulaAudit/|Sorbet/})
end.to_yaml
   .sub('inherit_from: "../Library/.rubocop.yml"', 'inherit_from: "../.rubocop.yml"')
homebrew_docs_workflow_yaml = homebrew_repository_path/docs_workflow_yaml
homebrew_vale_ini = homebrew_repository_path/vale_ini

target_gemfile_locks = []
dependabot_config_yaml = YAML.load_file(dependabot_template_yaml)
# Every synced repository, including this one and `brew`, updates on Friday,
# between the Wednesday sync-shared-config jobs.
# This maximises the chance of a single sync per week handling both any
# changes and any dependabot updates.
dependabot_config_yaml["updates"].each do |update|
  update["schedule"]["day"] = "friday" if update["schedule"]
end
dependabot_config_yaml["updates"] = dependabot_config_yaml["updates"].filter_map do |update|
  bundler_ecosystem = false
  package_ecosystem = update["package-ecosystem"]
  ecosystem_file = case package_ecosystem
  when "bundler"
    bundler_ecosystem = true
    "Gemfile.lock"
  when "cargo"
    "Cargo.toml"
  when "devcontainers"
    ".devcontainer/devcontainer.json"
  when "docker"
    "Dockerfile"
  when "npm"
    "package.json"
  when "pip"
    "requirements.txt"
  when "opentofu"
    ".terraform.lock.hcl"
  when "uv"
    "uv.lock"
  end

  keep_update = if (update_directories = update["directories"])
    update_directories.select! do |directory|
      next package_ecosystem == "github-actions" && repository_name == "actions" if directory == "/*"

      ecosystem_file_path = (target_directory_path/".#{directory}/#{ecosystem_file}")
      next unless ecosystem_file_path.exist?

      target_gemfile_locks << ecosystem_file_path if bundler_ecosystem

      true
    end
    update["directories"] = update_directories
    update_directories.any?
  elsif (update_directory = update.fetch("directory"))
    (target_directory_path/".#{update_directory}/#{ecosystem_file}").exist?
  else
    true
  end
  next unless keep_update

  update
end
licenses_enabled = dependabot_config_yaml["updates"].any? do |update|
  license_package_ecosystems.include?(update["package-ecosystem"])
end
dependabot_config = dependabot_config_yaml.to_yaml

custom_ruby_version_repos = %w[
  patchelf.rb
  ruby-macho
].freeze
custom_rubocop_repos = %w[
  ci-orchestrator-private
  patchelf.rb
  ruby-macho
].freeze
# These repositories don't get the synced CodeRabbit configuration or CODEOWNERS.
# brew is excluded for now and homebrew-core and homebrew-cask permanently.
# .github is excluded because it can sync changes to other repositories.
# private owns a Security Team-reviewed approval policy and tests the shared CODEOWNERS entries itself.
coderabbit_excluded_repositories = %w[
  brew
  homebrew-core
  homebrew-cask
  private
  .github
].freeze
# Each entry is an approved opt-in for that repository. Keep repository names lowercase.
coderabbit_auto_approve_authors = {
  "advisory-database" => ["p-linnane"],
}.freeze
template_check_repositories = %w[
  BrewUI
  brew
  homebrew-core
  homebrew-cask
].freeze
rejected_docs_basenames = %w[
  _config.yml
  CNAME
  index.md
  README.md
].freeze

deprecated_zizmor_yml = ".github/zizmor.yml"

out, err, status = Open3.capture3("git", "-C", target_directory, "ls-files", "-z")
raise err unless status.success?

tracked_files = out.split("\0")

out, err, status = Open3.capture3("git", "-C", target_directory, "ls-files", "-z", "--others", "--exclude-standard")
raise err unless status.success?

# Local syncs can run on checkouts with uncommitted template changes, so look at the files that are actually there.
working_tree_files = (tracked_files + out.split("\0")).select { |path| (target_directory_path/path).exist? }

swift_manifests = ["Package.swift", "Package.resolved"].freeze
licenses_enabled ||= tracked_files.any? { |path| swift_manifests.include?(File.basename(path)) }

ruby_manifests = %w[Gemfile Gemfile.lock Rakefile].freeze
uses_ruby = tracked_files.any? do |path|
  path.end_with?(".rb", ".rbi", ".rake", ".gemspec") ||
    ruby_manifests.include?(File.basename(path))
end

puts "Detecting changes…"
[
  ruby_version,
  docs,
  docs_workflow_yaml,
  vale_ini,
  "Gemfile",
  rubocop_yaml,
  coderabbit_config_ts,
  codeowners,
  *template_sources.keys,
  dependabot_yaml,
  *license_check_paths,
  check_template_rb,
  deprecated_zizmor_yml,
  actionlint_workflow_yaml,
  *check_workflow_yamls,
  stale_issues_and_prs_workflow_yaml,
  codeql_extensions_homebrew_actions_yml,
].each do |path|
  target_path = target_directory_path/path
  target_path.dirname.mkpath

  if [ruby_version, rubocop_yaml].include?(path)
    next if path == ruby_version && custom_ruby_version_repos.include?(repository_name)
    next if path == rubocop_yaml && custom_rubocop_repos.include?(repository_name)

    unless uses_ruby
      FileUtils.rm_f target_path
      next
    end
  end

  case path
  when docs
    source_docs = if repository_name == "brew"
      next unless private_repository_path

      private_repository_path/docs
    else
      homebrew_docs
    end

    next if path == target_path.to_s
    next unless target_path.exist?
    next unless target_path.directory?

    Find.find(source_docs.to_s) do |docs_path|
      docs_path = Pathname(docs_path)
      docs_path_basename = docs_path.basename.to_s
      next Find.prune if docs_path_basename == "vendor"
      next if docs_path.directory?
      next if rejected_docs_basenames.include?(docs_path_basename)

      docs_path_subpath = docs_path.to_s.delete_prefix("#{source_docs}/")
      next if docs_path_subpath.start_with?("_includes/", "_layouts/", "_sass/", "assets/css/", *shared_jekyll_paths)
      next if docs_path_subpath.start_with?("assets/img/") && !docs_path_subpath.start_with?("assets/img/docs/")

      target_docs_path = target_path/docs_path_subpath
      markdown = [".md", ".markdown"].include?(docs_path.extname)
      next if repository_name == "brew" && !markdown
      next if docs_path.extname == ".png"
      next if markdown && !target_docs_path.exist?
      next if target_docs_path.to_s.include?("vendor")

      # People edit shared Markdown docs in both brew and private, so the newest edit wins.
      if markdown && %w[brew private].include?(repository_name)
        next if FileUtils.identical?(docs_path, target_docs_path)

        file = "#{docs}/#{docs_path_subpath}"
        next if last_edited_at(source_docs.dirname, file) <= last_edited_at(target_directory_path, file)
      end

      target_docs_path.dirname.mkpath

      if [ruby_version, "Gemfile"].include?(docs_path_basename) &&
         (target_directory_path/docs_path_basename).exist?
        FileUtils.rm_f target_docs_path
        Dir.chdir target_path do
          FileUtils.ln_s "../#{docs_path_basename}", "."
        end
      elsif docs_path_basename == ".rubocop.yml"
        FileUtils.rm_f target_docs_path
        target_docs_path.write(
          "# This file is synced from `Homebrew/brew` by the `.github` repository, do not modify it directly.\n" \
          "#{homebrew_docs_rubocop_config}\n",
        )
      elsif docs_path != target_docs_path
        FileUtils.rm_f target_docs_path if target_docs_path.symlink?
        FileUtils.cp docs_path, target_docs_path
      end
    end
  when docs_workflow_yaml, vale_ini
    # The docs templates are from the `brew` repository so we don't want to "sync" them.
    next if repository_name == "brew"

    docs_path = target_directory_path/docs
    next unless docs_path.exist?
    next unless docs_path.directory?

    path = case path
    when docs_workflow_yaml then homebrew_docs_workflow_yaml
    when vale_ini           then homebrew_vale_ini
    else raise "Unexpected path: #{path}"
    end
    next if path == target_path.to_s

    contents = keep_newer_action_pins(path.read, target_path)
    FileUtils.rm_f target_path
    target_path.write(
      "# This file is synced from `Homebrew/brew` by the `.github` repository, do not modify it directly.\n" \
      "#{contents}\n",
    )
  when ruby_version
    target_path = target_directory_path/"Library/Homebrew/#{ruby_version}" if repository_name == "brew"

    if target_path.exist?
      target_ruby_version = target_path.read.chomp

      # Don't downgrade the Ruby version even if Portable Ruby was downgraded.
      next if Gem::Version.new(homebrew_ruby_version) < Gem::Version.new(target_ruby_version)
    end

    target_path.write("#{homebrew_ruby_version}\n")
  when "Gemfile"
    next if repository_name == "brew" || custom_ruby_version_repos.include?(repository_name)
    next unless target_path.file?

    contents = target_path.read
    updated_contents = contents.sub(/^ruby file: "\.ruby-version"$/) do
      (homebrew_docs/"Gemfile").read.lines.grep(/\Aruby /).fetch(0).chomp
    end
    target_path.write(updated_contents) if contents != updated_contents
  when rubocop_yaml
    FileUtils.rm_f target_path
    target_path.write(
      "# This file is synced from `Homebrew/brew` by the `.github` repository, do not modify it directly.\n" \
      "#{homebrew_rubocop_config}\n",
    )
  when coderabbit_config_ts
    next if coderabbit_excluded_repositories.include?(repository_name)

    authors = coderabbit_auto_approve_authors.fetch(repository_name.downcase, []).map(&:downcase)
    contents = format(
      Pathname(".github/actions/sync/coderabbit.template.ts").read,
      auto_approve_authors: authors.to_json,
    )
    FileUtils.rm_f target_path
    target_path.write(
      "// This file is synced from the `.github` repository, do not modify it directly.\n" \
      "#{contents}",
    )
  when codeowners
    next if coderabbit_excluded_repositories.include?(repository_name)

    # GitHub reads only the first CODEOWNERS it finds: .github/, the root, then docs/.
    # Reject duplicates so maintainers do not edit an ownership file GitHub ignores.
    used_codeowners, *ignored_codeowners = codeowners_paths.select { |other| (target_directory_path/other).exist? }
    if ignored_codeowners.any?
      abort "#{repository_name}: GitHub ignores #{ignored_codeowners.join(" and ")} in favour of #{used_codeowners}."
    end

    template_contents = Pathname(codeowners_template).read
    used_contents = (target_directory_path/used_codeowners).read if used_codeowners
    if used_contents && !used_contents.start_with?(codeowners_header)
      # Preserve repository-owned rules instead of installing a .github/CODEOWNERS that would shadow them.
      # The shared entries make lead maintainers own CODEOWNERS, so they must approve any later override.
      entries = used_contents.lines.map(&:split)
      missing_entries = template_contents.lines.filter_map do |line|
        next if line.start_with?("#")

        pattern, *owners = line.split
        next if pattern.nil?
        next if entries.any? do |entry_pattern, *entry_owners|
          entry_pattern == pattern && (owners - entry_owners).empty?
        end

        line.strip
      end
      if missing_entries.any?
        abort "#{repository_name}: #{used_codeowners} is missing these entries from #{codeowners_template}:\n" \
              "#{missing_entries.join("\n")}"
      end
      next
    end

    FileUtils.rm_f target_path
    target_path.write("#{codeowners_header}#{template_contents}")
  when dependabot_yaml, denied_licenses_txt, licenses_workflow_yaml, check_licenses_sh, actionlint_workflow_yaml,
       check_issues_workflow_yaml, check_prs_workflow_yaml, stale_issues_and_prs_workflow_yaml,
       codeql_extensions_homebrew_actions_yml
    contents = if path == dependabot_yaml
      dependabot_config
    else
      next if path == target_path.to_s

      # ensure we don't replace the non-dependabot template files in this repository
      next if repository_name == ".github"

      if license_check_paths.include?(path) && !licenses_enabled
        FileUtils.rm_f target_path
        next
      end

      if check_workflow_yamls.include?(path) && template_check_repositories.none?(repository_name)
        FileUtils.rm_f target_path
        next
      end

      Pathname(path).read
                    .chomp
    end
    contents = keep_newer_action_pins(contents, target_path)

    header = "# This file is synced from the `.github` repository, do not modify it directly.\n"
    # Keep a shebang on the first line so synced shell scripts still pass ShellCheck.
    if contents.start_with?("#!")
      shebang, contents = contents.split("\n", 2)
      header = "#{shebang}\n#{header}"
    end

    FileUtils.rm_f target_path
    target_path.write("#{header}#{contents}\n")
  when check_template_rb
    next if path == target_path.to_s
    next if repository_name == ".github"

    FileUtils.rm_f target_path
  when deprecated_zizmor_yml
    next unless target_path.exist?

    git "-C", target_directory, "rm", path
  when *template_sources.keys
    # A template here would become the default for every repository without one, including unsynced ones.
    next if repository_name == ".github"

    # Install templates once and then leave them to the repository, like any template it already has.
    contents = format(Pathname(template_sources.fetch(path)).read, repository: "Homebrew/#{repository_name}")
    if path == pull_request_template
      own_templates = working_tree_files.grep(existing_pull_request_template) - [path]
      # GitHub prefers `.github/`, so remove an unedited synced template once the repository adds its own elsewhere.
      FileUtils.rm_f target_path if own_templates.any? && target_path.file? && target_path.read == contents
      next if own_templates.any?
    elsif working_tree_files.any?(existing_issue_template)
      next
    end
    next if target_path.exist?

    target_path.write(contents)
  else
    next if path == target_path.to_s

    FileUtils.cp path, target_path
  end
end

if brewsh_repository_path && repository_name != "brew.sh"
  theme_site_path = case repository_name
  when "formulae.brew.sh"
    target_directory_path
  else
    target_docs_path = target_directory_path/docs
    target_docs_path if target_docs_path.directory?
  end

  if theme_site_path
    shared_theme_paths = %w[_includes _layouts].flat_map do |theme_path|
      source_path = brewsh_repository_path/theme_path
      next [] unless source_path.directory?

      Find.find(source_path.to_s).filter_map do |path|
        path = Pathname(path)
        next if path.directory?

        path.to_s.delete_prefix("#{brewsh_repository_path}/")
      end
    end

    shared_jekyll_paths.each do |path|
      shared_theme_paths << path if (brewsh_repository_path/path).file?
    end

    read_front_matter = lambda do |path|
      next {} unless path.file?

      contents = path.read
      front_matter = contents.match(/\A---\s*\n(.*?)\n---\s*\n/m)
      next {} unless front_matter

      YAML.safe_load(front_matter[1], permitted_classes: [Symbol], aliases: true) || {}
    rescue Psych::Exception
      {}
    end

    layout_path = lambda do |site_path, layout_name|
      %w[html json md markdown].filter_map do |extension|
        path = site_path/"_layouts/#{layout_name}.#{extension}"
        path if path.file?
      end.first
    end

    required_layouts = []
    config_yml = theme_site_path/"_config.yml"
    if config_yml.file?
      config = YAML.safe_load(config_yml.read, permitted_classes: [Symbol], aliases: true) || {}
      Array(config["defaults"]).each do |default|
        required_layouts << default.dig("values", "layout")
      end
    end
    has_posts = (theme_site_path/"_posts").directory?

    Find.find(theme_site_path.to_s) do |path|
      path = Pathname(path)
      relative_path = path.to_s.delete_prefix("#{theme_site_path}/")
      if path.directory?
        next Find.prune if %w[.git .jekyll-cache _site assets vendor].include?(path.basename.to_s)
        next Find.prune if relative_path.start_with?("_includes", "_layouts", "bin")

        next
      end
      next unless %w[.html .md .markdown].include?(path.extname)

      required_layouts << read_front_matter.call(path)["layout"]
    end

    theme_paths = shared_jekyll_paths.dup
    seen_layouts = []
    until required_layouts.empty?
      layout = required_layouts.shift
      next if layout.to_s.empty? || seen_layouts.include?(layout)

      seen_layouts << layout
      source_layout_path = layout_path.call(brewsh_repository_path, layout)
      target_layout_path = layout_path.call(theme_site_path, layout)

      if source_layout_path
        theme_paths << source_layout_path.to_s.delete_prefix("#{brewsh_repository_path}/")
        required_layouts << read_front_matter.call(source_layout_path)["layout"]
      elsif target_layout_path
        required_layouts << read_front_matter.call(target_layout_path)["layout"]
      end
    end

    required_includes = theme_paths.filter_map do |theme_path|
      next unless theme_path.start_with?("_layouts/")

      (brewsh_repository_path/theme_path).read.scan(/{%-?\s*include\s+([^"'\s%]+|"[^"]+"|'[^']+')/).flatten
    end.flatten

    until required_includes.empty?
      include_path = required_includes.shift
      include_path = include_path.delete_prefix("'").delete_prefix('"').delete_suffix("'").delete_suffix('"')
      next if include_path == "feed.html" && !has_posts

      theme_path = "_includes/#{include_path}"
      # `exclude?` is not available in all Ruby contexts this script may run in.
      # rubocop:disable Homebrew/NegateInclude
      next if theme_paths.include?(theme_path) || !shared_theme_paths.include?(theme_path)
      # rubocop:enable Homebrew/NegateInclude

      theme_paths << theme_path
      required_includes.concat(
        (brewsh_repository_path/theme_path).read.scan(/{%-?\s*include\s+([^"'\s%]+|"[^"]+"|'[^']+')/).flatten,
      )
    end

    source_assets = theme_paths.filter_map do |theme_path|
      source_path = brewsh_repository_path/theme_path
      next unless source_path.file?

      source_path.read.scan(%r{"/assets/([^/]+)/}).flatten
    end.flatten.uniq

    source_assets.each do |asset_type|
      target_path = theme_site_path/"assets/#{asset_type}"
      if asset_type == "img"
        next unless target_path.directory?

        target_path.children.select(&:file?).each { |child| FileUtils.rm_f child }
        target_path.rmdir if target_path.children.empty?
      else
        FileUtils.rm_rf target_path
      end
    end

    (shared_theme_paths - theme_paths).each do |theme_path|
      FileUtils.rm_f theme_site_path/theme_path
    end

    theme_paths.each do |theme_path|
      source_path = brewsh_repository_path/theme_path
      next unless source_path.exist?

      if source_path.directory?
        Find.find(source_path.to_s) do |path|
          path = Pathname(path)
          next if path.directory?

          relative_path = path.to_s.delete_prefix("#{source_path}/")
          target_path = theme_site_path/theme_path/relative_path
          next if path == target_path

          target_path.dirname.mkpath
          FileUtils.cp path, target_path
          FileUtils.chmod path.stat.mode, target_path
        end
      else
        target_path = theme_site_path/theme_path
        next if source_path == target_path

        target_path.dirname.mkpath
        FileUtils.cp source_path, target_path
        FileUtils.chmod source_path.stat.mode, target_path
      end
    end

    %w[_includes _layouts].each do |theme_path|
      target_path = theme_site_path/theme_path
      next unless target_path.directory?

      Find.find(target_path.to_s) do |path|
        path = Pathname(path)
        next if path.directory?

        contents = path.read
        updated_contents = contents.gsub(%r{\{\{\s*"/assets/(css|img)/([^"]+)"\s*\|\s*relative_url\s*\}\}}) do
          "#{brewsh_assets_url}/assets/#{Regexp.last_match(1)}/#{Regexp.last_match(2)}"
        end
        unless has_posts
          updated_contents = updated_contents
                             .gsub("form-action 'self' https://buttondown.email;", "form-action 'self';")
                             .gsub("The `jekyll-feed` and `jekyll-seo-tag` plugins use",
                                   "The `jekyll-seo-tag` plugin uses")
                             .gsub("control this behavior in the plugins,", "control this behavior in the plugin,")
          updated_contents = updated_contents.gsub(
            /
              \n\s*\{%\s*if\s+site\.feed\s+and\s+site\.posts\.size\s*>\s*0\s*-?%\}
              \n\s*\{%\s*include\s+feed\.html\s*-?%\}
              \n\s*\{%\s*endif\s*-?%\}
            /x,
            "",
          )
        end
        path.write updated_contents if contents != updated_contents
      end
    end

    Find.find(theme_site_path.to_s) do |path|
      path = Pathname(path)
      relative_path = path.to_s.delete_prefix("#{theme_site_path}/")
      if path.directory?
        next Find.prune if %w[.git .jekyll-cache _site vendor].include?(path.basename.to_s)
        next Find.prune if relative_path.start_with?("assets")

        next
      end
      next unless [".html", ".md", ".markdown", ".yml", ".yaml"].include?(path.extname)

      contents = path.read
      updated_contents = contents.gsub(%r{(:\s*["']?)/assets/img/([^/"'\s]+)(["']?)}) do
        "#{Regexp.last_match(1)}#{brewsh_assets_url}/assets/img/#{Regexp.last_match(2)}#{Regexp.last_match(3)}"
      end
      path.write updated_contents if contents != updated_contents
    end
  end
end

# Update Gemfile.lock if it exists, based on the Bundler and Ruby versions.
#
# We don't need to sync non-docs Gemfiles in Homebrew/brew because they are the source of truth.
target_gemfile_locks.each do |target_gemfile_lock|
  is_docs_lock = target_gemfile_lock.dirname.basename.to_s == docs

  # Skip non-docs Gemfile.lock for brew since it's the source of truth.
  next if repository_name == "brew" && !is_docs_lock

  target_directory_path = target_gemfile_lock.dirname
  Dir.chdir target_directory_path do
    require "bundler"
    bundler_version = Bundler::Definition.build(
      homebrew_gemfile,
      homebrew_gemfile_lock,
      false,
    ).locked_gems.bundler_version
    ruby_args = custom_ruby_version_repos.include?(repository_name) ? [] : ["--ruby"]
    puts "Running bundle update (with Bundler #{bundler_version})..."
    Dir.mktmpdir do |tmpdir|
      safe_system(
        { "BUNDLE_PATH" => tmpdir },
        "bundle", "update", *ruby_args, "--bundler=#{bundler_version}", "--quiet",
        out: "/dev/null"
      )
    end
  end
end

out, err, status = Open3.capture3("git", "-C", target_directory, "status", "--porcelain", "--ignore-submodules=dirty")
raise err unless status.success?

target_directory_path_changed = !out.chomp.empty?

unless target_directory_path_changed
  puts "No changes detected."
  exit
end

git "-C", target_directory, "add", "--all"

out, err, status = Open3.capture3("git", "-C", target_directory, "diff", "--name-only", "--staged", "--no-renames")
raise err unless status.success?

modified_paths = out.lines.map(&:chomp)

modified_paths.each do |modified_path|
  puts "Detected changes to #{modified_path}."
  git "-C", target_directory, "commit", modified_path, "--message",
      "#{File.basename(modified_path)}: update to match main configuration", "--quiet"
end
puts

if ENV["GITHUB_ACTIONS"]
  File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |f|
    f.puts "pull_request=true"
  end
end
