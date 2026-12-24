# frozen_string_literal: true

require "bundler"
require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

# Subprocess fixtures for the standalone sync script.
module SharedConfigHelpers
  def prepare_target(directory)
    write(".ruby-version", "4.0.6\n", directory:)
    write(".rubocop.yml", "# original configuration\n", directory:)
    git("init", "--quiet", directory:)
    git("config", "user.name", "Test", directory:)
    git("config", "user.email", "test@example.invalid", directory:)
    git("config", "commit.gpgsign", "false", directory:)
    git("config", "core.hooksPath", File::NULL, directory:)
  end

  def write(path, contents = "", directory: target)
    path = directory/path
    path.dirname.mkpath
    path.write(contents)
  end

  def run_command(*args, env: {}, **options)
    # Do not pass bundle exec's Gemfile, RUBYOPT or PATH into the standalone script.
    Bundler.with_unbundled_env do
      env = {
        "PATH"             => "#{workdir}/bin:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch("PATH")}",
        "BUNDLE_TEST_ARGS" => bundle_args.to_s,
        "GITHUB_ACTIONS"   => nil,
        "GITHUB_OUTPUT"    => nil,
      }.merge(env)
      Open3.capture2e(env, *args, chdir: source_repository, **options)
    end
  end

  def successful_command(*args, **options)
    output, status = run_command(*args, **options)
    expect(status).to be_success, "#{args.join(" ")} failed (#{status.exitstatus}):\n#{output}"
    output
  end

  def git(*args, directory: target, **options)
    successful_command("git", "-C", directory.to_s, *args, **options).chomp
  end

  def tracked_templates(pattern)
    git("ls-files").lines(chomp: true).grep(pattern)
  end

  def commit_fixture(directory: target, day: 1)
    git("add", "--all", directory:)
    git("commit", "--quiet", "--message", "Fixture", directory:, env: committed_on(day))
  end

  def committed_on(day)
    { "GIT_COMMITTER_DATE" => "2026-01-0#{day}T00:00:00Z" }
  end

  def edit_shared_doc(contents, day:, directory: target)
    write("docs/Shared.md", contents, directory:)
    commit_fixture(directory:, day:)
  end

  # Commit an edit on the first day but merge its pull request later.
  def merge_shared_doc(contents, title:, day:)
    git("switch", "--quiet", "--create", "topic")
    edit_shared_doc(contents, day: 1)
    git("switch", "--quiet", "-")
    git("merge", "--quiet", "--no-ff", "--message", "Merge pull request #1 from Homebrew/topic\n\n#{title}", "topic",
        env: committed_on(day))
  end

  def sync_target(*args, directory: target, **options)
    bundle_args.write("")
    successful_command(RbConfig.ruby, ".github/actions/sync/shared-config.rb",
                       directory.to_s, brew_repository.to_s, *args, **options)
  end

  def expect_sync_failure(*messages)
    head = git("rev-parse", "HEAD")
    output, status = run_command(RbConfig.ruby, ".github/actions/sync/shared-config.rb",
                                 target.to_s, brew_repository.to_s)
    expect(status).not_to be_success, output
    messages.each { |message| expect(output).to include(message) }
    expect(git("rev-parse", "HEAD")).to eq(head)
  end

  def expect_no_ruby_config
    expect(target/".ruby-version").not_to exist
    expect(target/".rubocop.yml").not_to exist
  end

  def expect_no_bundle
    expect(bundle_args.read).to be_empty
  end

  def expect_bundle_update(ruby: true)
    bundler_version = (brew_repository/"Library/Homebrew/Gemfile.lock").read
                      .split("BUNDLED WITH\n").last.strip
    args = ["update", *(ruby ? ["--ruby"] : []), "--bundler=#{bundler_version}", "--quiet"]
    expect(bundle_args.readlines(chomp: true)).to eq(args)
  end

  def expect_idempotent_sync(*args)
    head = git("rev-parse", "HEAD")
    sync_target(*args)
    expect(git("rev-parse", "HEAD")).to eq(head)
  end

  def expect_coderabbit_config(opted_in: false, directory: target)
    successful_command("node", "-", (directory/coderabbit_config).to_s, opted_in.to_s, stdin_data: <<~'JS')
      const assert = require("node:assert/strict");
      const fs = require("node:fs");
      const { stripTypeScriptTypes } = require("node:module");
      const vm = require("node:vm");
      const source = fs.readFileSync(process.argv[2], "utf8");
      // Type stripping cannot catch Set<never> inference for an empty author list.
      assert.ok(source.includes("const autoApproveAuthors = new Set<string>("),
        "Keep author sets explicitly typed so empty lists accept string lookups");
      const optedIn = process.argv[3] === "true";
      const sandbox = { defineConfig: (config) => config };
      vm.runInNewContext(stripTypeScriptTypes(source)
        .replace(/^import \{ defineConfig \} from "@coderabbitai\/config"\n/m, "")
        .replace("export default ", "globalThis.config = "), sandbox);

      for (const fullName of ["Homebrew/advisory-database", "homebrew/advisory-database", "Homebrew/other"]) {
        for (const author of ["p-linnane", "P-Linnane", "P-LINNANE", "someone-else", null]) {
          const config = sandbox.config({ repo: { fullName }, pr: author === null ? null : { author } });
          const expected = optedIn && author !== null && author.toLowerCase() === "p-linnane";
          assert.equal(config.reviews.request_changes_workflow, expected, `${fullName}: ${author}`);
          assert.equal(config.inheritance, true);
          assert.equal(Object.hasOwn(config.reviews, "allow_author_approval"), false);
        }
      }
      assert.ok(!source.includes("advisory-database"), "Repository selection belongs in the sync script");
      if (!optedIn) assert.ok(!source.includes("p-linnane"), "Do not distribute another repository's author list");
    JS
  end

  def repin(contents, repository, sha, version)
    contents.gsub(%r{(?<=uses: #{Regexp.escape(repository)})(/[^@\s]+)?@\h{40} # \S+}) do
      "#{Regexp.last_match(1)}@#{sha} # #{version}"
    end
  end

  def synced_contents(path)
    contents = (source_repository/path).read
    if contents.start_with?("#!")
      shebang, contents = contents.split("\n", 2)
      "#{shebang}\n#{sync_header}#{contents}"
    else
      sync_header + contents
    end
  end
end

# Run with brew's bundled RSpec; BREW_REPOSITORY may point at a clean brew snapshot.
RSpec.describe "shared configuration sync" do
  include SharedConfigHelpers

  let(:source_repository) { Pathname(__dir__).join("../../..").realpath }
  let(:brew_repository) { Pathname(ENV.fetch("BREW_REPOSITORY")).realpath }
  let(:workdir) { Pathname(Dir.mktmpdir("shared-config-")) }
  let(:repository) { "no-ruby" }
  let(:target) { workdir/repository }
  let(:bundle_args) { workdir/"bundle-args" }
  let(:sync_header) { "# This file is synced from the `.github` repository, do not modify it directly.\n" }
  let(:codeowners) { ".github/CODEOWNERS" }
  let(:coderabbit_config) { ".coderabbit.config.ts" }
  let(:codeowners_template) { (source_repository/".github/actions/sync/codeowners.template").read }
  let(:expected_codeowners) { sync_header + codeowners_template }
  let(:expected_coderabbit_config) do
    reference = workdir/"reference"
    prepare_target(reference)
    commit_fixture(directory: reference)
    sync_target(directory: reference)
    expect_coderabbit_config(directory: reference)
    (reference/coderabbit_config).read
  end
  let(:own_codeowners) do
    entries = codeowners_template.lines.reject { |line| line.start_with?("#") }
                                 .map { |line| "#{line.chomp} @MikeMcQuaid\n" }.join
    "docs/Support-Tiers.md  @Homebrew/lead-maintainers @MikeMcQuaid\n#{entries}"
  end
  let(:incomplete_codeowners) do
    entries = own_codeowners.lines.reject { |line| line.include?("coderabbit*") }.join
    "#{entries}/.coderabbit*  @Homebrew/maintainers\n"
  end
  let(:pull_request_template) { ".github/PULL_REQUEST_TEMPLATE.md" }
  let(:expected_templates) do
    {
      pull_request_template               => "pull_request.template.md",
      ".github/ISSUE_TEMPLATE/bug.yml"    => "issue_bug.template.yml",
      ".github/ISSUE_TEMPLATE/config.yml" => "issue_config.template.yml",
    }.transform_values do |source|
      format((source_repository/".github/actions/sync/#{source}").read,
             repository: "Homebrew/#{File.basename(repository)}")
    end
  end
  let(:issue_templates) { expected_templates.keys - [pull_request_template] }
  let(:own_template) { "- [ ] Have you run `make test`?\n" }
  let(:original_gemfile) { "source \"https://rubygems.org\"\n\nruby file: \".ruby-version\"\n\ngem \"rake\"\n" }
  let(:custom_gemfile) { "source \"https://rubygems.org\"\n\ngem \"rake\"\n" }
  let(:expected_gemfile) do
    ruby_requirement = (brew_repository/"docs/Gemfile").read.lines.grep(/^ruby /).fetch(0).chomp
    "source \"https://rubygems.org\"\n\n#{ruby_requirement}\n\ngem \"rake\"\n"
  end
  let(:template_workflows) { %w[check-issues check-prs] }
  let(:license_paths) do
    %w[.github/denied-licenses.txt .github/workflows/licenses.yml .github/scripts/check-licenses.sh]
  end

  before do
    (workdir/"bin").mkpath
    # Test configuration selection and migration order without installing dependencies.
    (workdir/"bin/bundle").write <<~'SH'
      #!/bin/sh
      printf '%s\n' "$@" >> "$BUNDLE_TEST_ARGS"
      for arg in "$@"; do
        if [ "$arg" = --ruby ] && [ -f Gemfile ] && grep -q '^ruby file: "\.ruby-version"$' Gemfile; then
          echo 'Ruby requirement must be migrated before updating the lockfile.' >&2
          exit 1
        fi
      done
    SH
    (workdir/"bin/bundle").chmod(0755)
    prepare_target(target)
  end

  after do
    FileUtils.remove_entry(workdir)
  end

  it "removes Ruby configuration and installs CodeRabbit and CODEOWNERS without Ruby files, repeatedly" do
    commit_fixture
    2.times do
      sync_target
      expect_no_ruby_config
      expect_no_bundle
    end
    expect_coderabbit_config
    expect((target/coderabbit_config).read).to eq(expected_coderabbit_config)
    expect((target/codeowners).read).to eq(expected_codeowners)
  end

  it "appends pull request output on Actions only when the sync changes files" do
    output_file = workdir/"github-output"
    output_file.write("existing=value\n")
    env = { "GITHUB_ACTIONS" => "true", "GITHUB_OUTPUT" => output_file.to_s }
    commit_fixture
    sync_target(env:)
    expect(output_file.read).to eq("existing=value\npull_request=true\n")

    head = git("rev-parse", "HEAD")
    sync_target(env:)
    expect(git("rev-parse", "HEAD")).to eq(head)
    expect(output_file.read).to eq("existing=value\npull_request=true\n")
  end

  it "leaves GitHub output untouched outside Actions" do
    output_file = workdir/"github-output"
    output_file.write("existing=value\n")
    commit_fixture
    sync_target(env: { "GITHUB_OUTPUT" => output_file.to_s })
    expect(output_file.read).to eq("existing=value\n")
  end

  context "with an opted-in repository" do
    let(:repository) { "advisory-database" }

    it "replaces custom CodeRabbit and outdated synced CODEOWNERS, then makes no further commits" do
      write coderabbit_config, "export default { inheritance: false }\n"
      write codeowners, "#{sync_header}* @Homebrew/maintainers\n"
      commit_fixture
      sync_target
      expect_coderabbit_config(opted_in: true)
      expect((target/codeowners).read).to eq(expected_codeowners)
      expect_idempotent_sync
    end

    it "selects identical CodeRabbit configuration for a mixed-case repository name" do
      commit_fixture
      sync_target
      expected = (target/coderabbit_config).read
      mixed_case_target = workdir/"mixed-case/Advisory-Database"
      prepare_target(mixed_case_target)
      commit_fixture(directory: mixed_case_target)
      sync_target(directory: mixed_case_target)
      expect_coderabbit_config(opted_in: true, directory: mixed_case_target)
      expect((mixed_case_target/coderabbit_config).read).to eq(expected)
    end
  end

  %w[brew homebrew-core homebrew-cask private .github].each do |name|
    context "with CodeRabbit excluded for #{name}" do
      let(:repository) { "coderabbit-excluded/#{name}" }

      it "does not install shared files or overwrite existing configuration" do
        custom_codeowners = ".coderabbit.config.ts @Homebrew/lead-maintainers\n"
        custom_config = "export default { reviews: { request_changes_workflow: false } }\n"
        write "CODEOWNERS", custom_codeowners
        commit_fixture
        sync_target
        expect(target/coderabbit_config).not_to exist
        expect(target/codeowners).not_to exist
        expect((target/"CODEOWNERS").read).to eq(custom_codeowners)
        write coderabbit_config, custom_config
        commit_fixture
        sync_target
        expect((target/coderabbit_config).read).to eq(custom_config)
      end
    end
  end

  %w[.github/CODEOWNERS CODEOWNERS docs/CODEOWNERS].each do |path|
    context "with repository-owned #{path}" do
      it "preserves complete rules with additional owners without shadowing them" do
        write path, own_codeowners
        commit_fixture
        sync_target
        expect((target/path).read).to eq(own_codeowners)
        expect_coderabbit_config
        expect((target/coderabbit_config).read).to eq(expected_coderabbit_config)
        if path != codeowners
          expect(target/codeowners).not_to exist
        end
      end

      it "rejects missing rules and wrong owners without changing the file or committing" do
        write path, own_codeowners
        commit_fixture
        sync_target
        write path, incomplete_codeowners
        commit_fixture
        expect_sync_failure("#{path} is missing these entries",
                            "/.coderabbit*  @Homebrew/lead-maintainers",
                            "/coderabbit*   @Homebrew/lead-maintainers")
        expect((target/path).read).to eq(incomplete_codeowners)
      end
    end
  end

  [[".github/CODEOWNERS", "CODEOWNERS"], ["CODEOWNERS", "docs/CODEOWNERS"]].each do |used, ignored|
    it "rejects #{ignored} shadowed by #{used} without committing" do
      write used, own_codeowners
      write ignored, own_codeowners
      commit_fixture
      expect_sync_failure("GitHub ignores #{ignored} in favour of #{used}")
      if used != codeowners
        expect(target/codeowners).not_to exist
      end
    end
  end

  it "installs issue and pull request templates linking to the repository, repeatedly" do
    commit_fixture
    sync_target
    expected_templates.each { |path, contents| expect((target/path).read).to eq(contents) }
    expect((target/pull_request_template).read).to include("https://github.com/Homebrew/no-ruby/pulls")
    expect((target/".github/ISSUE_TEMPLATE/bug.yml").read).to include("https://github.com/Homebrew/no-ruby/issues")
    expect_idempotent_sync
  end

  it "keeps an installed template after the repository edits it" do
    commit_fixture
    sync_target
    write pull_request_template, own_template
    commit_fixture
    expect_idempotent_sync
    expect((target/pull_request_template).read).to eq(own_template)
  end

  it "removes an unedited pull request template once the repository adds its own elsewhere" do
    commit_fixture
    sync_target
    write "PULL_REQUEST_TEMPLATE.md", own_template
    commit_fixture
    sync_target
    expect(target/pull_request_template).not_to exist
    expect(tracked_templates(/pull_request_template/i)).to eq(["PULL_REQUEST_TEMPLATE.md"])
    expect_idempotent_sync
  end

  it "keeps the pull request template when the repository's own one is deleted but not committed" do
    commit_fixture
    sync_target
    write "PULL_REQUEST_TEMPLATE.md", own_template
    commit_fixture
    FileUtils.rm target/"PULL_REQUEST_TEMPLATE.md"
    sync_target
    expect((target/pull_request_template).read).to eq(expected_templates.fetch(pull_request_template))
  end

  it "installs issue templates when the last one is deleted but not committed" do
    write ".github/ISSUE_TEMPLATE/feature.yml", own_template
    commit_fixture
    FileUtils.rm target/".github/ISSUE_TEMPLATE/feature.yml"
    sync_target
    issue_templates.each do |issue_template|
      expect((target/issue_template).read).to eq(expected_templates.fetch(issue_template))
    end
  end

  {
    ".github/PULL_REQUEST_TEMPLATE.md"   => /pull_request_template/i,
    "PULL_REQUEST_TEMPLATE.md"           => /pull_request_template/i,
    ".github/ISSUE_TEMPLATE/feature.yml" => /issue_template/i,
  }.each do |path, pattern|
    it "keeps an uncommitted #{path} without adding a shared template beside it" do
      commit_fixture
      write path, own_template
      sync_target
      expect((target/path).read).to eq(own_template)
      expect(tracked_templates(pattern)).to eq([path])
    end
  end

  %w[
    .github/PULL_REQUEST_TEMPLATE.md
    .github/pull_request_template.md
    PULL_REQUEST_TEMPLATE.md
    docs/pull_request_template.md
    .github/PULL_REQUEST_TEMPLATE/bug_fix.md
  ].each do |path|
    it "keeps a repository's own pull request template at #{path} and installs issue templates" do
      write path, own_template
      commit_fixture
      sync_target
      expect((target/path).read).to eq(own_template)
      expect(tracked_templates(/pull_request_template/i)).to eq([path])
      issue_templates.each do |issue_template|
        expect((target/issue_template).read).to eq(expected_templates.fetch(issue_template))
      end
    end
  end

  %w[
    .github/ISSUE_TEMPLATE/feature.yml
    .github/ISSUE_TEMPLATE/config.yml
    ISSUE_TEMPLATE/bug.md
    docs/ISSUE_TEMPLATE/bug.md
  ].each do |path|
    it "keeps a repository's own issue template at #{path} and installs the pull request template" do
      write path, own_template
      commit_fixture
      sync_target
      expect((target/path).read).to eq(own_template)
      expect(tracked_templates(/issue_template/i)).to eq([path])
      expect((target/pull_request_template).read).to eq(expected_templates.fetch(pull_request_template))
    end
  end

  %w[
    .github/issue_template.md
    ISSUE_TEMPLATE.md
    docs/ISSUE_TEMPLATE.md
  ].each do |path|
    it "installs issue templates alongside the retired single-file template at #{path}" do
      write path, own_template
      commit_fixture
      sync_target
      expect((target/path).read).to eq(own_template)
      issue_templates.each do |issue_template|
        expect((target/issue_template).read).to eq(expected_templates.fetch(issue_template))
      end
    end
  end

  context "with the .github repository" do
    let(:repository) { "source/.github" }

    it "does not install templates" do
      commit_fixture
      sync_target
      expected_templates.each_key { |path| expect(target/path).not_to exist }
    end
  end

  %w[
    Package.swift
    Package.resolved
    Tools/Lint/Package.swift
    Tools/Lint/Package.resolved
    App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
  ].each do |filename|
    it "syncs license checks for tracked #{filename}, then removes them when it is deleted" do
      write filename
      commit_fixture
      sync_target
      license_paths.each { |path| expect((target/path).read).to eq(synced_contents(path)) }
      source_shebang = (source_repository/".github/scripts/check-licenses.sh").readlines.first
      expect(source_shebang).to start_with("#!")
      expect((target/".github/scripts/check-licenses.sh").readlines.first).to eq(source_shebang)
      expect_no_ruby_config
      expect_no_bundle
      updates = YAML.load_file(target/".github/dependabot.yml").fetch("updates")
      expect(updates.map { |update| update["package-ecosystem"] }).not_to include("swift")
      expect_idempotent_sync

      git "rm", "--quiet", filename
      commit_fixture
      sync_target
      license_paths.each { |path| expect(target/path).not_to exist }
    end
  end

  it "ignores untracked Swift manifests" do
    commit_fixture
    write "Package.swift"
    write "Package.resolved"
    sync_target
    license_paths.each { |path| expect(target/path).not_to exist }
  end

  it "keeps license checks for npm after the last Swift manifest is deleted" do
    write "Package.swift"
    write "package.json"
    commit_fixture
    sync_target
    expect((target/".github/workflows/licenses.yml").size).to be_positive
    git "rm", "--quiet", "Package.swift"
    commit_fixture
    sync_target
    license_paths.each { |path| expect((target/path).size).to be_positive }
  end

  ["lib/example.rb", "types/example.rbi", "tasks/example.rake", "example.gemspec",
   "Gemfile", "nested/Gemfile", "Gemfile.lock", "Rakefile", "lib/with\nnewline.rb"].each do |filename|
    it "installs Ruby configuration for tracked #{filename.inspect}" do
      write filename
      (target/".ruby-version").unlink
      (target/".rubocop.yml").unlink
      commit_fixture
      sync_target
      expect((target/".ruby-version").size).to be_positive
      expect((target/".rubocop.yml").size).to be_positive
      if filename == "Gemfile.lock"
        expect_bundle_update
      else
        expect_no_bundle
      end
    end
  end

  it "ignores untracked Ruby files" do
    commit_fixture
    write "untracked.rb"
    sync_target
    expect_no_ruby_config
    expect_no_bundle
  end

  it "preserves a Ruby version newer than Portable Ruby" do
    portable_version = (brew_repository/"Library/Homebrew/vendor/portable-ruby-version").read
    version_bump_int = portable_version.split(".").first.to_i + 1
    newer_version = "#{version_bump_int}.0.0\n"
    write ".ruby-version", newer_version
    write "example.rb"
    commit_fixture
    sync_target
    expect((target/".ruby-version").read).to eq(newer_version)
    expect_idempotent_sync
  end

  context "with action pins in synced workflows" do
    let(:newer_sha) { "a" * 40 }
    let(:newer_version) { "9999.1.1.1" }

    it "keeps newer pins per repository and takes newer source pins, repeatedly" do
      workflow = ".github/workflows/actionlint.yml"
      newer = repin(synced_contents(workflow), "Homebrew/actions", newer_sha, newer_version)
      write workflow, repin(newer, "actions/checkout", "b" * 40, "v1.0.0")
      commit_fixture
      sync_target
      expect((target/workflow).read).to eq(newer)
      expect_idempotent_sync
    end

    it "keeps newer pins in the docs workflow synced from brew" do
      workflow = ".github/workflows/docs.yml"
      write "docs/index.md"
      commit_fixture
      sync_target
      synced = (target/workflow).read
      newer = repin(synced, "Homebrew/actions", newer_sha, newer_version)
      expect(newer).not_to eq(synced)
      write workflow, newer
      commit_fixture
      sync_target
      expect((target/workflow).read).to eq(newer)
      expect_idempotent_sync
    end

    it "ignores pins without a comparable version" do
      workflow = ".github/workflows/actionlint.yml"
      write workflow, repin(synced_contents(workflow), "Homebrew/actions", newer_sha, "main")
      commit_fixture
      sync_target
      expect((target/workflow).read).to eq(synced_contents(workflow))
    end

    it "ignores commented-out pins" do
      workflow = ".github/workflows/actionlint.yml"
      synced = synced_contents(workflow)
      write workflow, "#{synced}# uses: Homebrew/actions/setup-homebrew@#{newer_sha} # #{newer_version}\n"
      commit_fixture
      sync_target
      expect((target/workflow).read).to eq(synced)
    end

    it "keeps newer quoted and differently spaced pins" do
      workflow = ".github/workflows/actionlint.yml"
      newer = repin(synced_contents(workflow), "Homebrew/actions", newer_sha, newer_version)
      write workflow, newer.gsub(%r{uses: (Homebrew/actions/\S+@\h{40})}, "uses:  '\\1'")
      commit_fixture
      sync_target
      expect((target/workflow).read).to eq(newer)
    end
  end

  %w[root root-with-lock docs shared-docs dangling-docs first-sync-docs].each do |layout|
    it "migrates the #{layout} Gemfile layout before updating lockfiles and is idempotent" do
      if %w[root root-with-lock shared-docs].include?(layout)
        write "Gemfile", original_gemfile
      end
      if layout == "root-with-lock"
        write "Gemfile.lock"
      elsif layout != "root"
        (target/"docs").mkpath
        if layout == "dangling-docs"
          FileUtils.ln_s "../Gemfile", target/"docs/Gemfile"
        else
          write "docs/Gemfile", original_gemfile
        end
        write "docs/Gemfile.lock"
        if layout == "first-sync-docs"
          FileUtils.mv target/".ruby-version", target/"docs/.ruby-version"
        end
      end
      commit_fixture
      sync_target
      if layout == "root"
        expect_no_bundle
      else
        expect_bundle_update
      end
      if %w[docs dangling-docs first-sync-docs].include?(layout)
        expect(target/"Gemfile").not_to exist
        expect(target/"docs/Gemfile").not_to be_symlink
        expect((target/"docs/Gemfile").read).to eq((brew_repository/"docs/Gemfile").read)
      else
        expect((target/"Gemfile").read).to eq(expected_gemfile)
        if layout == "shared-docs"
          expect((target/"docs/Gemfile").readlink.to_s).to eq("../Gemfile")
        end
      end
      if layout == "first-sync-docs"
        expect((target/"docs/.ruby-version").readlink.to_s).to eq("../.ruby-version")
      end
      expect_idempotent_sync
      expect_no_bundle if layout == "root"
    end
  end

  %w[ruby-macho patchelf.rb].each do |name|
    context "with custom Ruby configuration in #{name}" do
      let(:repository) { name }

      it "preserves the Gemfile, Ruby version and RuboCop config and only updates Bundler" do
        write "Gemfile", custom_gemfile
        write "Gemfile.lock"
        commit_fixture
        sync_target
        expect_bundle_update(ruby: false)
        expect((target/"Gemfile").read).to eq(custom_gemfile)
        expect((target/".ruby-version").read).to eq("4.0.6\n")
        expect((target/".rubocop.yml").read).to eq("# original configuration\n")
      end
    end
  end

  context "with a custom Ruby file requirement" do
    let(:repository) { "custom-ruby-file/ruby-macho" }

    it "preserves the requirement and only updates Bundler" do
      write ".ruby-version", "#{RUBY_VERSION}\n"
      write "Gemfile", original_gemfile
      write "Gemfile.lock"
      commit_fixture
      sync_target
      expect_bundle_update(ruby: false)
      expect((target/"Gemfile").read).to eq(original_gemfile)
      expect((target/".ruby-version").read).to eq("#{RUBY_VERSION}\n")
    end
  end

  context "with brew lockfiles" do
    let(:repository) { "brew-with-lockfiles/brew" }

    it "updates only the docs lockfile" do
      %w[Gemfile.lock Library/Homebrew/Gemfile.lock docs/Gemfile.lock].each { |path| write path }
      commit_fixture
      sync_target
      expect_bundle_update
    end
  end

  shared_examples "the newest edit to a shared doc wins" do
    let(:shared_doc) { target/"docs/Shared.md" }

    before do
      prepare_target(source)
      edit_shared_doc "Original\n", day: 1, directory: source
      edit_shared_doc "Original\n", day: 1
    end

    it "copies a newer edit from the source, repeatedly" do
      edit_shared_doc "Older\n", day: 2
      edit_shared_doc "Newer\n", day: 3, directory: source
      sync_target(*source_args)
      expect(shared_doc.read).to eq("Newer\n")
      expect_idempotent_sync(*source_args)
    end

    it "keeps a newer edit in the target" do
      edit_shared_doc "Older\n", day: 2, directory: source
      edit_shared_doc "Newer\n", day: 3
      sync_target(*source_args)
      expect(shared_doc.read).to eq("Newer\n")
    end

    it "goes by when a pull request was merged, not when its edit was committed" do
      merge_shared_doc "Merged last\n", title: "Edit shared doc", day: 3
      edit_shared_doc "Merged first\n", day: 2, directory: source
      sync_target(*source_args)
      expect(shared_doc.read).to eq("Merged last\n")
    end

    it "does not count a merged sync as an edit" do
      merge_shared_doc "Synced\n", title: "Synchronize shared configuration", day: 3
      edit_shared_doc "Edited\n", day: 2, directory: source
      sync_target(*source_args)
      expect(shared_doc.read).to eq("Edited\n")
    end

    it "fails without the full history of the source" do
      edit_shared_doc "Newer\n", day: 2, directory: source
      head = git("rev-parse", "HEAD", directory: source)
      (source/".git/shallow").write("#{head}\n")
      output, status = run_command(RbConfig.ruby, ".github/actions/sync/shared-config.rb",
                                   target.to_s, brew_repository.to_s, *source_args)
      expect(status).not_to be_success, output
      expect(output).to include("#{source} must have its full Git history")
      expect(shared_doc.read).to eq("Original\n")
    end
  end

  context "with private docs syncing to brew" do
    let(:repository) { "private-docs/brew" }
    let(:source) { workdir/"private" }
    let(:source_args) { ["", source.to_s] }

    it_behaves_like "the newest edit to a shared doc wins"

    it "updates existing Markdown, preserves public-only files and configuration, and is idempotent" do
      private_docs = workdir/"private/docs"
      (private_docs/"nested").mkpath
      prepare_target(private_docs.parent)
      write "docs/nested/Shared.md", "Public version\n"
      write "docs/nested/Shared.markdown", "Public version\n"
      write "docs/Public.md", "Public only\n"
      write "docs/_config.yml", "Public configuration\n"
      write "docs/nested/Shared.txt", "Public text\n"
      (private_docs/"_config.yml").write("Private configuration\n")
      (private_docs/"nested/Shared.txt").write("Private text\n")
      (private_docs/"Private.txt").write("Private only\n")
      %w[md markdown].each do |extension|
        (private_docs/"nested/Shared.#{extension}").write("Private version\n")
        (private_docs/"Private.#{extension}").write("Private only\n")
      end
      commit_fixture
      commit_fixture directory: private_docs.parent, day: 2
      sync_target "", private_docs.parent.to_s
      %w[md markdown].each do |extension|
        expect((target/"docs/nested/Shared.#{extension}").read)
          .to eq((private_docs/"nested/Shared.#{extension}").read)
        expect(target/"docs/Private.#{extension}").not_to exist
      end
      expect((target/"docs/Public.md").read).to eq("Public only\n")
      expect((target/"docs/_config.yml").read).to eq("Public configuration\n")
      expect((target/"docs/nested/Shared.txt").read).to eq("Public text\n")
      expect(target/"docs/Private.txt").not_to exist
      expect_idempotent_sync "", private_docs.parent.to_s
    end
  end

  context "with public docs syncing to private" do
    let(:repository) { "forward/private" }

    it_behaves_like "the newest edit to a shared doc wins" do
      let(:source) { workdir/"brew" }
      let(:source_args) { [] }
      # Use a minimal brew fixture so these examples control the history of its docs.
      let(:brew_repository) do
        brew = super()
        %w[.github .vale.ini Library docs/.rubocop.yml].each do |path|
          (source/path).dirname.mkpath
          FileUtils.ln_s brew/path, source/path
        end
        source
      end
    end

    it "replaces docs files other than Markdown" do
      write "docs/Rakefile", "# Private version\n"
      commit_fixture
      sync_target
      expect((target/"docs/Rakefile").read).to eq((brew_repository/"docs/Rakefile").read)
    end
  end

  it "replaces existing Markdown with the brew source in other repositories" do
    write "docs/FAQ.md", "Local version\n"
    commit_fixture
    sync_target
    expect((target/"docs/FAQ.md").read).to eq((brew_repository/"docs/FAQ.md").read)
  end

  it "preserves a custom Ruby requirement" do
    write "Gemfile", "ruby \">= 3.3\"\n"
    commit_fixture
    sync_target
    expect((target/"Gemfile").read).to eq("ruby \">= 3.3\"\n")
    expect_no_bundle
  end

  context "with ci-orchestrator-private" do
    let(:repository) { "ci-orchestrator-private" }

    it "preserves custom RuboCop configuration but removes an unused Ruby version" do
      commit_fixture
      sync_target
      expect(target/".ruby-version").not_to exist
      expect((target/".rubocop.yml").read).to eq("# original configuration\n")
      expect_no_bundle
    end
  end

  %w[brew homebrew-core homebrew-cask BrewUI no-template-checks].each do |name|
    context "with template workflows in #{name}" do
      let(:repository) { name }

      it "syncs or removes issue and PR checks according to the repository" do
        template_workflows.each do |workflow|
          write ".github/workflows/#{workflow}.yml", "# Custom #{workflow} workflow\n"
        end
        commit_fixture
        sync_target
        expect_no_bundle
        template_workflows.each do |workflow|
          path = ".github/workflows/#{workflow}.yml"
          if name == "no-template-checks"
            expect(target/path).not_to exist
          else
            expect((target/path).read).to eq(synced_contents(path))
          end
        end
      end
    end
  end

  it "fails Git inspection outside a repository before modifying Ruby configuration" do
    FileUtils.rm_rf(target/".git")
    write ".ruby-version", "keep\n"
    write ".rubocop.yml", "keep\n"
    output, status = run_command(RbConfig.ruby, ".github/actions/sync/shared-config.rb",
                                 target.to_s, brew_repository.to_s, env: { "LC_ALL" => "C" })
    expect(status).not_to be_success, output
    expect(output).to include("fatal: not a git repository")
    expect((target/".ruby-version").read).to eq("keep\n")
    expect((target/".rubocop.yml").read).to eq("keep\n")
  end
end
