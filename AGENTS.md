# shrine-aws-lambda: Agent Entry Point

This repository is the Ruby gem `shrine-aws-lambda`, a plugin for the [Shrine](https://github.com/shrinerb/shrine) file attachment toolkit. The rules below apply to every task.

**Known problems:** read the section "Known problems" before you run a check. When you fix a problem, remove it from that section in the same PR.

## Purpose

The plugin starts an AWS Lambda function for a file that is already in an S3 bucket. The function sends its result to a callback URL of the application. Keep each step of this flow:

1. The application saves a record with a cached file. A background job then calls `Shrine::Attacher.lambda_process`.
2. The plugin builds the payload for the function, which the gem calls the assembly. The method `lambda_process_versions` of the uploader gives the function name and the versions. The payload holds a signing key. The plugin derives the key from its `signing_secret` option, and the record does not hold it.
3. The plugin starts the function with the invocation type `Event`. The plugin thus does not wait for the result.
4. The function sends the result in a signed `PUT` request to the callback URL. This is the `callback_url` option of the plugin, or the `callbackURL` that the uploader sets in the assembly.
5. The endpoint of the application calls `Shrine::Attacher.lambda_authorize`. This method derives the key from the context of the request. It checks the signature before it reads the class or the record of the context. Then the endpoint calls `lambda_save` on the attacher, which stores the result in the record.

Two other repositories take part in this flow:

- [lambda-image-resize.js](https://github.com/texpert/lambda-image-resize.js) is the function. It resizes an image from the S3 cache bucket and stores the versions.
- [rails_6_rss_reader](https://github.com/texpert/rails_6_rss_reader) is the application that tests the whole flow, with a direct upload from the browser to S3.

A change of the payload or of the result must agree with the function. Read `index.js` of the function before such a change.

`README.md` gives the setup, the usage and an example of the endpoint.

## Layout

- `lib/shrine/plugins/aws_lambda.rb` is the plugin. `lib/shrine/plugins/aws_lambda/version.rb` holds the version of the gem.
- `spec/shrine/plugins/aws_lambda_spec.rb` holds the specs. They stub the AWS clients and use an SQLite database in memory, so they need no AWS account.
- `spec/fixtures/` holds the headers and the body of one callback request.
- `spec/support/` holds the helpers of the specs: a fake file and the set-up of the stubbed storages and of the database.
- `.rubocop.yml` holds the lint settings, with the lists of cops in `enabled.yml` and `disabled.yml`.
- `bin/` holds the binstubs of the checks: `rubocop`, `rspec` and `bundle-audit`. Bundler generated them (`bundle binstubs`), and the lint does not read them. For the audit, Bundler also writes `bin/bundler-audit`, which starts the same program: do not add it.
- `gemfiles/shrine_min.gemfile` pins the lowest Shrine version that the gemspec allows. One job of CI uses it (section "CI"). Its lockfile is not in the git tree.
- `.github/workflows/` holds the workflows `ci.yml`, `experimental.yml` and `release.yml` (section "CI").
- `.tool-versions` pins the Ruby version. `Gemfile.lock` is a tracked file. It has the `ruby` platform and no `CHECKSUMS` section: keep both after each `bundle` command.

## Ground rules

- **Branch first.** Start from the latest `main`, which is the default branch. `develop` and `shrine-3` are old branches. Use the prefix `feature/`, `fix/`, `security/` or `release/`. A release also goes through a PR (`README.md`, "Preparing a release").
- **Support range.** The gem supports Ruby 3.3 or later and Shrine 3.11 or later (`README.md`, "Requirements"). An application that uses Active Record needs Active Record 8.0 or later, which is also the lowest version of the specs. `.tool-versions` pins a newer Ruby, so the local specs do not find a method that Ruby 3.3 lacks. CI runs the specs on Ruby 3.3, and also on the lowest Shrine version (section "CI"). When you change the lowest Shrine version in the gemspec, change it in `gemfiles/shrine_min.gemfile` in the same PR.
- **Specs.** A code change ships with specs. A refactor that keeps the behaviour, and a change of docs or config only, need no spec. Say so when a spec is not feasible. The `.rspec` file loads `spec/spec_helper.rb` before each run (`--require spec_helper`), so do not write `require 'spec_helper'` in a spec file.
- **Approval.** Make no commit and no push before the user approves it. Also wait for approval before you publish the gem on RubyGems or a release on GitHub. A published gem version cannot be replaced.
- **Prose.** A reader must understand all prose easily. Write short sentences in the active voice, in British English, with plain words. This applies to code comments, commit messages, PR titles and descriptions, spec descriptions and Markdown files.
- **Changelog.** Each PR adds one entry to the `Unreleased` section of `CHANGELOG.md`, also when it changes no code. Never add an entry for a commit or for one correction of the PR: the details go into the PR description. You write the entry in the PR (`README.md`, "Changelog"). Only the PR of a release has no entry of its own: it adds the entries of the Dependabot PRs (`README.md`, "Preparing a release"). `github_changelog_generator` is only a fallback: it writes the whole file again from the merged PRs, so it replaces the entries that the PRs added.

## Checks before a commit

Run the checks in this order before each commit that touches a code file. A code file is any file except a Markdown file.

`README.md` asks for the lint and the specs before each commit, but some commits need fewer checks:

- A commit that changes only Markdown files needs no check.
- A commit that changes only code comments needs the lint alone. A magic comment, such as `# frozen_string_literal: true`, is code.
- A commit that changes only spec descriptions, the strings of `describe`, `context` and `it`, needs the lint alone.

A commit that changes a mix of code comments, spec descriptions and Markdown files also needs the lint alone.

| Check | Command |
|---|---|
| lint | `bin/rubocop -A`, on the whole repository, before the specs |
| specs | `bin/rspec`, on the whole suite |
| audit | `bin/bundle-audit check --update`, only for a commit that changes the gemspec or `Gemfile.lock` |

Each command is a binstub of the `bin/` folder. Use the binstub, not `bundle exec`, also in a workflow. The suite has one spec file and runs in a few seconds, so each spec run takes all of it. The audit compares the gem versions of `Gemfile.lock` with the known advisories, and it needs network access. The gem has no other check.

## Known problems

This section lists only the problems that make a check fail on an unchanged `main`. No such problem is known at this time. When you find one, add it here with the way to work around it. Tell the user about any other defect of the gem, and do not write it here: this repository is public.

## CI

The suite workflow is `CI` (`.github/workflows/ci.yml`), which runs on each pull request and on each push to `main`. It has four jobs:

- `test` runs `bin/rspec` on Ruby 3.3, 3.4, 4.0 and 4.1. Each Ruby version has a job of its own, with the name `test (Ruby <version>)`.
- `test (Ruby 3.3, lowest Shrine)` runs `bin/rspec` on Ruby 3.3 with `BUNDLE_GEMFILE=gemfiles/shrine_min.gemfile`. That file pins the lowest Shrine version that the gemspec allows, and Bundler resolves the other gems anew at each run.
- `lint` runs `bin/rubocop`, without the `-A` flag, on the Ruby of `.tool-versions`.
- `audit` runs `bin/bundle-audit check --update` on the Ruby of `.tool-versions`. A new advisory can thus fail this job on a commit that changes no gem version.

The workflow `Test upcoming versions` (`.github/workflows/experimental.yml`) runs on the same events. Its job `test (Ruby head)` runs `bin/rspec` on `head`, the development version of Ruby. It is not a suite workflow: its failure stops no merge and no release. When it fails, tell the user, and find whether the cause is in the gem, in a dependency or in Ruby.

In `CI` and `Test upcoming versions`, a new push to a pull request stops the run of the commit before it. A newer run never stops a run on `main`, so each push to `main` gets its own result. The `concurrency` setting of these two workflows gives each run on `main` a group of its own. Keep that setting: in a shared group, GitHub cancels a run that waits when a newer run enters the group.

The workflow `Release` (`.github/workflows/release.yml`) publishes a version of the gem on RubyGems, then makes the tag and the GitHub release (`README.md`, "Publishing a release"). It is not a suite workflow, and only the user starts it: never start it yourself. All its runs share one `concurrency` group, so that only one release runs at a time.

Each job of `CI` and `Test upcoming versions`, except `test (Ruby 3.3, lowest Shrine)`, installs the gem versions of `Gemfile.lock`. Dependabot looks for updates of the gems and of the GitHub Actions each day (`.github/dependabot.yml`).
