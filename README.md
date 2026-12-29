# Shrine::Plugins::AwsLambda
Provides [AWS Lambda] integration for the [Shrine] File Attachment toolkit for Ruby applications

This is a gem, renamed from the initial [shrine-lambda](https://github.com/texpert/shrine-lambda) to [shrine-aws-lambda](https://github.com/texpert/shrine-aws-lambda) for clarity

## Description

### AWS Lambda

[AWS Lambda] is a serverless computing platform provided by [Amazon] as a part of the [Amazon Web Services]. It is a 
compute service that could run someone's uploaded code in response to events and/or requests, and automatically manages 
and scales the compute resources required by that code.

### Shrine

[Shrine] is the best and most versatile file attachment toolkit for Ruby applications, developed by [Janko 
Marohnić][Janko]. It has a vast collection of plugins with support for direct uploads, background processing and 
deleting, processing on upload or on-the-fly, and ability to use with other ORMs

### Shrine-AWS-Lambda

Shrine-AWS-Lambda is a plugin for invoking [AWS Lambda] functions for processing files already stored in some [AWS S3 
bucket][AWS S3]. Specifically, it was designed for invoking an image resizing [AWS Lambda] function like [this 
one][lambda-image-resize], but it could be used to invoke any other function, due to [Shrine]'s modular plugin 
architecture design.

The function is invoked to run asynchronously. Function's result will be sent by [AWS Lambda] back to the 
invoking application in a HTTP request's payload. The HTTP request would target a callback URL specified in the 
Shrine-AWS-Lambda's setup. So, the invoking application must provide a HTTP endpoint (a webhook) to catch the results.

#### Requirements

Shrine-AWS-Lambda needs Ruby 3.3 or later and [Shrine] 3.11 or later. For Ruby 2.7 to 3.2, or for [Shrine] 3.4 to 3.10,
use the 0.2.1 release. An application that uses Active Record needs Active Record 8.0 or later.

#### Setup

Add the Shrine-AWS-Lambda gem to the application's Gemfile:

```ruby
gem 'shrine-aws-lambda'
```

Run `$ bundle install` command in the application's root folder to install the gem.


Note, that for working with AWS, the AWS credentials (the `access_key_id` and the `secret_access_key`) should be set 
either in the [Shrine] initializer, or in [default profile][AWS profiles] in the `~/.aws` folder.

```ruby
# config/initializers/shrine.rb:

# ...

  s3_options = { access_key_id:     'your_aws_access_key_id',
                 secret_access_key: 'your_aws_secret_access_key',
                 region:            'your AWS bucket region' }
```

Also, for Lambda functions to work, various [AWS Lambda permissions] should be managed on the [Amazon Web Services] side.

In the initializer file of [Shrine], register the Shrine-AWS-Lambda plugin with the `:callback_url` and
`:signing_secret` parameters. Then call `Shrine.lambda_function_list`. This call gets the functions list from
[AWS Lambda] when the application starts, and stores it in `Shrine.opts[:lambda_function_list]` for the checks of
`lambda_process`:

```ruby
# config/initializers/shrine.rb:

# ...

  # Set `signing_secret` before this call. The text after this block gives two examples.
  Shrine.plugin :aws_lambda, s3_options.merge(callback_url:   "https://#{ENV.fetch('APP_HOST')}/lambda",
                                              signing_secret: signing_secret)
  Shrine.lambda_function_list
```

The `:signing_secret` parameter is a long random value that only the application knows. The plugin derives from it the
key that the Lambda function signs its request with, so the record does not hold this key. The plugin raises an error
when the value is empty or not a `String`. The job that calls `lambda_process` and the endpoint that receives the request must use the
same value. When the value changes, the application refuses the result of each function that already runs.

A [Rails] application can derive the value from its `secret_key_base`:

```ruby
  signing_secret = OpenSSL::HMAC.hexdigest('SHA256', Rails.application.secret_key_base, 'shrine-aws-lambda')
```

It can also keep a value of its own in its credentials, which `bin/rails secret` can make:

```ruby
  signing_secret = Rails.application.credentials.aws[:lambda_signing_secret]
```

Do not call `Rails.application.key_generator` in an initializer or in a `to_prepare` block. Rails can then derive the
keys of its cookies with another digest, and the application then cannot read its older cookies.

By default, Shrine-AWS-Lambda is using the S3 bucket named `:cache` for retrieving the original file, and the `:store` 
named S3 bucket for storing the resulting files.

Shrine-AWS-Lambda saves the records through the `activerecord` or the `sequel` plugin of [Shrine], so load one of them in
the Shrine initializer.

Shrine-AWS-Lambda uses the [Shrine backgrounding plugin] for asynchronous operation, so this plugin should be also 
included into the Shrine's initializer.

Here is a full example of a Shrine initializer of a [Rails] application using a [Roda] endpoint for presigned_url 
(used for direct file uploads to [AWS S3]) and [AWS Lambda] callbacks):

```ruby
# config/initializers/shrine.rb:

# frozen_string_literal: true

require 'shrine'

if Rails.env.test?
  require 'shrine/storage/file_system'

  Shrine.storages = {
    cache: Shrine::Storage::FileSystem.new('public', prefix: 'uploads/cache'), 
    store: Shrine::Storage::FileSystem.new('public', prefix: 'uploads/store'),
  }
else
  require 'shrine/storage/s3'

  aws_credentials = Rails.application.credentials.aws

  s3_options = { access_key_id:     aws_credentials[:access_key_id],
                 secret_access_key: aws_credentials[:secret_access_key],
                 region:            'us-east-2' }

  if Rails.env.production?
    cache_bucket = store_bucket = aws_credentials.aws_s3_bucket
  else
    cache_bucket = 'texpert-test-cache'
    store_bucket = 'texpert-test-store'
  end

  Shrine.storages = { cache: Shrine::Storage::S3.new(prefix: 'cache', **s3_options.merge!(bucket: cache_bucket)), 
                      store: Shrine::Storage::S3.new(prefix: 'store', **s3_options.merge!(bucket: store_bucket)) }

  ActiveSupport::Reloader.to_prepare do
   lambda_callback_url = if Rails.env.development? && NGROK_ENABLED
                          "#{NGROK_URL}/rapi/lambda"
                         else
                          "https://#{ENV['APP_HOST'] || 'localhost'}/rapi/lambda"
                         end

   Shrine.plugin :aws_lambda, s3_options.merge!(
     callback_url:   lambda_callback_url,
     signing_secret: OpenSSL::HMAC.hexdigest('SHA256', Rails.application.secret_key_base, 'shrine-aws-lambda')
   )
   Shrine.lambda_function_list
  end
end

Shrine.plugin :activerecord
Shrine.plugin :backgrounding
Shrine.plugin :cached_attachment_data # for forms

Shrine.logger = Rails.logger
Shrine.plugin :instrumentation

Shrine.plugin :presign_endpoint, presign_options: lambda { |request|
 filename     = request.params['filename']
 extension    = File.extname(filename)
 content_type = Rack::Mime.mime_type(extension)

 { content_length_range: 0..1.gigabyte,                         # limit filesize to 1 GB
   content_disposition: "attachment; filename=\"#{filename}\"", # download with original filename
   content_type:        content_type }                          # set correct content type
}

Shrine.plugin :rack_file # for non-Rails apps
Shrine.plugin :remote_url, max_size: 1.gigabyte

Shrine::Attacher.promote_block { PromoteJob.enqueue(self.class.name, record.class.name, record.id, name, file_data) }
Shrine::Attacher.destroy_block { DeleteJob.enqueue(self.class.name, data) }
```

Take notice that the promote job is a default, not AWS Lambda job: 

```
Shrine::Attacher.promote_block { PromoteJob.enqueue(self.class.name, record.class.name, record.id, name, file_data) }
```

This is made to be able to use other than AWS storages in the test environment (like Shrine's `FileSystem` storage) 
and, also, other uploaders which are not using [AWS Lambda]. To use an AWS Lambda job, this job must be overridden 
to a `LambdaPromoteJob` directly in the uploaders' classes which will use [AWS Lambda] - see below in the **Usage** 
chapter. 
 
Another thing used in this initializer is the [ngrok-wrapper] gem for exposing the localhost to the world for 
catching the Lambda callback requests.

#### How it works

Shrine-AWS-Lambda works in such a way that an "assembly" should be created in the `LambdaUploader`, which contains all 
the information about how the file should be processed. The plugin derives a signing key from the `:signing_secret`,
the record, the attachment name and the cached file. The plugin adds the key to the assembly, in the metadata of the cached file.
The Lambda function signs its requests to the `:callback_url` with this key and with the AWS `:access_key_id` of its own
credentials. The record does not hold the key.

The plugin sends the key in the metadata field `key` of the cached file, so this field is reserved. In the assembly,
the plugin replaces a value that the application stored in this field. It also removes the field from the result that
it stores. An application that stores its own value in this field must use another name.

Processing itself happens asynchronously - the invoked Lambda function will issue a PUT HTTP request to the  
`:callback_url`, specified in the Shrine's initializer, with the request's payload containing the processing  
results. If the uploader overrides `callbackURL` in the assembly, the function sends its request to that URL.
A callback URL must be an HTTP or HTTPS URL with a host, and it can have 2,048 bytes at most. The plugin must also be
able to sign a request for it, which it cannot do for some queries, for example `?a=1&&b=2`. The plugin refuses each
request of the function for a URL that does not meet these conditions. For such a URL, `lambda_process` thus raises an
error and starts no function.

An endpoint of the application at this URL receives the request. The endpoint authorises the request, and then gives
the result to the `lambda_save` method.

To authorise the request, the plugin derives the key again, from the context that the function returns with its
result. It calculates the signature of the request with this key and with the `:access_key_id` of the function, which
the `Authorization` header of the request holds. Then it compares this signature with the signature in the same
header. Only after this check, the plugin reads the record that the context names.
It refuses the request if the record no longer holds the file that the function got.

A Lambda function of your own must return the context of its payload with its result. The plugin needs the attributes
`record`, `name`, `file` and `callback_url` of the context, without a change. It refuses a result that lacks one of
them. The context of a Sequel record on another server than the default one also has the attribute `server`, with
which the plugin finds the record.

Such a function must sign only the headers `host` and `x-amz-date` of its request, and `x-amz-security-token` when its
credentials have a session token. The plugin refuses a request that signs another header, for example `content-type`
or `x-amz-content-sha256`.

#### Limits

- **One invocation at a time for each cached file of an attachment.** The plugin derives the signing key from the
  `:signing_secret`, the record, the attachment name and the cached file. All invocations for the same record,
  attachment name and cached file thus get the same key. The plugin accepts a result of each of them while the record
  holds that cached file. `lambda_authorize` refuses a result when the record holds another file, for example the
  stored file of an earlier result. Do not run two invocations for one cached file of an attachment at the same time.

  `lambda_save` stores no result when the attachment in the database changed after `lambda_authorize` read the
  record. It compares the file in the database with the file that the function got. The endpoint can thus reload or
  lock the record between these two calls.
- **One secret for each environment.** Give each environment a `:signing_secret` of its own. With one secret in two
  environments, each of them can accept a request that the function signed for the other. An environment accepts
  such a request when its record with the same class and primary key holds the same cached file in the same
  attachment. For example, a staging database that is a copy of the production database holds such records.
- **The form of the callback URL.** The plugin and the function must sign the same text for the URL, and they write
  some URLs in different forms. For a URL that breaks one of the rules below, the application can lose each result.
  `lambda_process` raises an error only for some of those URLs. The rules cover the usual forms of a URL, and not
  each unusual form, so test one upload with each new callback URL. With the [lambda-image-resize] function, use a
  URL that follows each rule:
  - The scheme and the host are in lower case. The host has no percent escape, and the URL has no default port
    (`:443` for HTTPS, `:80` for HTTP).
  - The URL has no user name and no password, because the function does not send them.
  - The path has no `//`, no `.` segment, no `..` segment and no `'`.
  - A name or a value of the query holds an ASCII letter, a digit, `-`, `_`, `.` and `~` as they are. It holds each
    other character as a percent escape of its UTF-8 bytes, with upper-case hexadecimal digits, for example `%2B`
    for `+`.
  - The query has no `&&`, and it does not start with `&`.
  - The names of the query sort in the same order with their percent escapes and without them. For example, the
    function sorts the name `user%5Bid%5D` after `userToken`, and the plugin sorts it before.
- **A large integer as the primary key.** The function gets the primary key of the record in JSON, and returns it. A
  JavaScript function changes some integers above 2**53 (9,007,199,254,740,992). The plugin then refuses each result
  for that record.
- **A time as the primary key.** The function gets the primary key in JSON, where a time is a `String` by default,
  and returns it. By default, Active Support writes a time with three decimals of a second, and JSON without Active
  Support writes whole seconds. `lambda_authorize` looks for the record with this `String`, and it raises the error
  of the model if the model does not find the record. The model does not find a key with a part of a second that
  the `String` lacks. With three decimals, an example is a key with a part below one millisecond.

  The plugin does not support a time key that JSON holds as an object. `json/add/time` can make JSON hold a `Time`
  as an object. `json/add/time` does not change the JSON form of an `ActiveSupport::TimeWithZone`. By default, a
  time key of Active Record in a Rails application is an `ActiveSupport::TimeWithZone`.
- **A rollback in a callback of the model.** `lambda_save` saves the record inside the transaction of Shrine's
  `atomic_persist`, as the promotion of Shrine does. `raise ActiveRecord::Rollback` in an `after_save` callback thus
  does not roll the save back: `lambda_save` returns nil, and the record holds the stored file.
- **A cache of the model.** `lambda_process` starts the function only while the record in the database holds the
  cached file. `lambda_save` stores a result only while that record holds the file that the function got. For these
  two checks, the plugin turns off the query cache of Active Record. It also reads a Sequel model with the `caching`
  or the `static_cache` plugin through the dataset of the model, and not through its cache. The plugin thus does
  not call a lookup method that the application defines for such a model, for example `with_pk!`.

  A Sequel database can have a `:read_only` server, for example a replica that holds older data. The plugin then
  reads the record on the default server. It reads a record on another server, for example on a shard, on that
  server. The same applies to a record of a model whose dataset names a server. For such a database, the plugin does
  not call a lookup method of the application, such as `with_pk!`. For any Sequel database, it also calls no such
  method when the job or the context names the server of the record.

  Sequel still reads an associated record on the `:read_only` server. If the model reads the data of the attachment
  from such a record, the two checks can read older data.

  The plugin cannot turn off a cache of another kind, for example a cache of the application. A Sequel model can
  also read the data of the attachment from an associated record of a model with the `caching` plugin. The two
  checks can then read older data from that cache.

  With the default options of `static_cache`, a model refuses each save. For a record of such a model,
  `lambda_process` raises an error and starts no function.
- **A Sequel model with an async dataset.** With the `async_thread_pool` extension of Sequel, a model can have an
  async dataset. For such a model, the check and the write of `lambda_save` can run outside the transaction of
  Shrine's `atomic_persist`. `lambda_save` can then overwrite an attachment that another process saved between the
  check and the write. For a record that no longer exists, `lambda_save` raises `NoMethodError`, and not the error
  of the model.
- **The data of the attachment in another row.** `lambda_save` compares the files and saves the record under the
  lock that Shrine's `atomic_persist` takes on the row of the record. A model can keep the data of the attachment
  in another row, for example in the row of an association. That lock does not cover such a row. Another process
  can then save an attachment between the check and the write, and `lambda_save` can store the result over it.

#### Usage

Shrine-AWS-Lambda assemblies are built inside the `#lambda_process_versions` method in the `LambdaUploader` class:

```ruby
# app/uploaders/lambda_uploader.rb:

# frozen_string_literal: true

class LambdaUploader < Uploader
  unless Rails.env.test?
    Attacher.promote_block do
      LambdaPromoteJob.enqueue(self.class.name, record.class.name, record.id, name, file_data)
    end
  end

  plugin :upload_options, store: ->(_io, context) do
    if %i[avatar logo].include?(context[:name])
      {acl: "public-read"}
    else
      {acl: "private"}
    end
  end

  plugin :versions

  def lambda_process_versions(io, context)
    assembly = { function: 'ImageResizeOnDemand' } # Here the AWS Lambda function name is specified

    # Check if the original file format is a image format supported by the Sharp.js library
    if %w[image/gif image/jpeg image/pjpeg image/png image/svg+xml image/tiff image/x-tiff image/webp]
      .include?(io&.data&.dig('metadata', 'mime_type'))
      case context[:name]
        when :avatar
          assembly[:versions] =
            [{ name: :size40, storage: :store, width: 40, height: 40, format: :jpg }]
        when :logo
          assembly[:versions] =
            [{ name: :size270_180, storage: :store, width: 270, height: 180, format: :jpg }]
        when :doc
          assembly[:versions] =
            [
              { name: :size40, storage: :store, width: 40, height: 40, format: :png },
              { name: :size80, storage: :store, width: 80, height: 80, format: :jpg },
              { name: :size120, storage: :store, width: 120, height: 120, format: :jpg }
            ]
      end
    end
    assembly
  end
end
```

The above example is built to interact with the [lambda-image-resize] function, which is using the [Sharp] Javascript
library for image processing. It is not yet implemented in this function to use the `:target_storage` as default 
bucket for all the processed files, that's why the `:storage` key is specified on every file version. If the file's 
mime type is not supported by the [Sharp] library, no `:versions` will be inserted into the `:assembly` so the 
original file will just be copied to the `:store` S3 bucket.

The [Shrine upload_options plugin] is used to specify the S3 bucket ACL and the [Shrine versions plugin] is used to 
enable the uploader to deal with different processed versions of the original file.

The default options used by Shrine-AWS-Lambda plugin are the following:

```ruby
  { callbackURL:    Shrine.opts[:callback_url],
    copy_original:  true,
    storages:       { 'cache' => { name: 'cache_bucket_name', prefix: 'cache' },
                      'store' => { name: 'store_bucket_name', prefix: 'store' } },
    target_storage: :store }
```

The plugin takes the bucket name and the prefix in `storages` from the `:cache` and `:store` storages of [Shrine].

These options could be overridden in the `LambdaUploader` specifying them as the `assembly` keys:

```ruby
  assembly[:callbackURL]    = some_callback_url
  assembly[:copy_original]  = false               # If this is `false`, only the processed file versions will be stored     
  assembly[:target_storage] = :other_store
  assembly[:storages]       = %i[cache store other_store].to_h do |key|
    storage = Shrine.storages[key]
    [key.to_s, { name: storage.bucket.name, prefix: storage.prefix }]
  end
```

A key of the `assembly` hash, or of a hash in `storages`, can be a `Symbol` or a `String`. The plugin reads
`'callbackURL'` as `:callbackURL`. Give each storage one time in `storages`. For a name that the hash
gives as a `String` and as a `Symbol`, the function gets the later entry. In place of a hash, `storages` can be
an object with an `each_pair` method, for example a `Struct`. It can also be an `Array` of pairs of a name and a
storage.

Your `storages` hash replaces the default one, so name each storage that the function reads or writes.
`lambda_process` raises an error and starts no function when `storages` lacks the storage of the cached file. It
does the same for the target storage when `copy_original` is true, and for the storage of each version. Each version
must thus name its storage in the `:storage` key: the plugin does not use `:target_storage` in its place.

The [lambda-image-resize] function also needs the `:acl` upload option of each storage that it writes to. Thus add
`other_store` to the `upload_options` plugin of the uploader.

Any S3 buckets could be specified, as long as the buckets are defined in the Shrine's initializer file.


#### Webhook

Implement an endpoint at the `:callback_url`. It receives the result of the [AWS Lambda] function, authorises the
request and saves the result.
Here is an example of a [Roda] endpoint:

```ruby
# lib/rapi/base.rb:

# frozen_string_literal: true

# On Rails autoload is done by ActiveSupport from the `autoload_paths` - no need to require files
# require 'roda'
# require 'roda/plugins/json'
# require 'roda/plugins/static_routing'

module RAPI
  class Base < Roda
    plugin :json
    plugin :request_headers
    plugin :static_routing

    static_put '/lambda' do
      auth_result = Shrine::Attacher.lambda_authorize(request.headers, request.body.read)
      if !auth_result
        response.status = 403
        { 'Error' => 'Signature mismatch' }
      elsif auth_result.is_a?(Array)
        attacher = auth_result[0]
        if attacher.lambda_save(auth_result[1])
          { 'Result' => 'OK' }
        else
          response.status = 500
          { 'Error' => 'Backend record update error' }
        end
      else
        response.status = 500
        { 'Error' => 'Backend Lambda authorization error' }
      end
    end
  end
end
```

#### Backgrounding

Even though submitting a Lambda assembly doesn't require any uploading, it still does a HTTP request, so it is better 
to put it into a background job. This is configured in the `LambdaUploader` class:

```ruby
unless Rails.env.test?
  Attacher.promote_block do
    LambdaPromoteJob.enqueue(self.class.name, record.class.name, record.id, name, file_data)
  end
end
```

The block sends `record.id`, the primary key of an Active Record model. For a Sequel model, send `record.pk`, because
its primary key can have another name. A Sequel record can be on another server than the default one, for example on a
shard. For such a model, also send `server: record.this.opts[:server]`, and give it to `lambda_process` as a keyword
argument. The value is nil for a record on the default server.

Then the job file should be implemented:

```ruby
# app/jobs/lambda_promote_job.rb:

# frozen_string_literal: true

class LambdaPromoteJob < Que::Job
  def run(...)
    Shrine::Attacher.lambda_process(...)
  end
end
```

### Gem Maintenance

#### Development

The `.tool-versions` file pins the Ruby version for [mise] or [asdf]. The `Gemfile.lock` file is in the `git` tree, so
that each machine installs the same gem versions.

Install the gems:

```bash
$ bundle install
```

Run the lint and then the specs before each commit. Run the lint first, because an autocorrection can change the code:

```bash
$ bin/rubocop -A
$ bin/rspec
```

The specs need no AWS account. They use stubbed AWS responses and an SQLite database in memory.

After a change of the gemspec or of the `Gemfile.lock` file, also look for known vulnerabilities in the gems:

```bash
$ bin/bundle-audit check --update
```

The `CI` workflow (`.github/workflows/ci.yml`) runs on each pull request and on each push to `main`. It runs the specs
on Ruby 3.3, 3.4, 4.0 and 4.1, the lint and the audit of the gems. One more job runs the specs on Ruby 3.3 with the
lowest supported Shrine version, which `gemfiles/shrine_min.gemfile` pins.

The `Test upcoming versions` workflow (`.github/workflows/experimental.yml`) runs the specs on the development version
of Ruby. Its failure shows a possible problem with the next Ruby release. It does not fail the `CI` workflow.

In both workflows, a new push to a pull request stops the run of the commit before it. Each push to `main` gets its own
run, which a newer run does not stop.

#### Changelog

Each pull request adds one entry to the `CHANGELOG.md` file, also when it has many commits or corrects many defects.
The description of the pull request holds the details. Only the pull request of a release has no entry of its own.
The author of the pull request writes the entry, whether a person or an AI agent. The entry goes into the `Unreleased`
section at the top of the file, under one of the headings
`**Breaking changes:**`, `**Implemented enhancements:**`, `**Fixed bugs:**` or `**Merged pull requests:**`:

```markdown
## [Unreleased](https://github.com/texpert/shrine-aws-lambda/tree/HEAD)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/v0.2.1...HEAD)

**Fixed bugs:**

- A short description of the change [\#7](https://github.com/texpert/shrine-aws-lambda/pull/7) ([texpert](https://github.com/texpert))
```

After a release, the file has no `Unreleased` section. The next pull request with an entry adds the section again, with
the version of the last release in the `Full Changelog` link. If a pull request was open during the release, move its
entry into the new `Unreleased` section before the merge. If not, the entry stays in the section of the released version.

Dependabot cannot write an entry. The pull request of a release thus adds the entries of the Dependabot pull requests, as
the next section describes.

#### Preparing a release

The commands and the names below use `0.3.0` as the new version: put your version in its place. A tag and a changelog
heading of a new version have no `v` before the number. The tags up to `v0.2.1` have it.

To test the release procedure first, publish a prerelease, which is a version with a letter, such as `0.3.0.rc1`.
Bundler and `gem install` do not select a prerelease unless the user asks for one. The final version `0.3.0` then needs
a release pull request and a changelog section of its own.

Merge all the pull requests that should make it into the new release into the `main` branch, then checkout and pull the
branch. Create a branch for the release:

```bash
$ git checkout main
$ git pull
$ git checkout -b release/0.3.0
```

Write the new version number into the `lib/shrine/plugins/aws_lambda/version.rb` file. Then run `$ bundle install`,
which writes the new version into the `Gemfile.lock` file.

In the `CHANGELOG.md` file, change the heading and the link of the `Unreleased` section into those of the new version,
with the date of the release. If the file has no `Unreleased` section, add the section of the new version:

```markdown
## [0.3.0](https://github.com/texpert/shrine-aws-lambda/tree/0.3.0) (2026-12-28)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/v0.2.1...0.3.0)
```

The `Release` workflow takes the notes of the GitHub release from this section, which it finds by the version in the
heading. If the heading is still `Unreleased`, the workflow does not find the section, and the notes are only a list of
commits.

Then list the Dependabot pull requests that were merged since the last release. Give the date of that release to the
command:

```bash
$ gh pr list --repo texpert/shrine-aws-lambda --state merged --author app/dependabot --search 'merged:>=2022-06-01' --limit 100
```

Add an entry for each of them to the section of the new version, under the `**Merged pull requests:**` heading. Omit a
pull request that already has an entry under the last release:

```markdown
- Bump rubocop from 1.92.0 to 1.93.0 [\#8](https://github.com/texpert/shrine-aws-lambda/pull/8) ([dependabot[bot]](https://github.com/apps/dependabot))
```

The `github_changelog_generator` is only a fallback, for a release whose entries are missing from the `CHANGELOG.md`
file. It writes the whole file again from the titles and the labels of the merged pull requests, so it replaces the
entries that the pull requests added. Specify the new version as a `--future-release` command line parameter:

```bash
$ github_changelog_generator -u texpert -p shrine-aws-lambda --future-release 0.3.0
```

Then commit the changes, push the branch and open a pull request for the release:

```bash
$ git add .
$ git commit -m 'Preparing the new 0.3.0 release'
$ git push -u origin release/0.3.0
```

Give the pull request the label `release`. The `github_changelog_generator` leaves a pull request with this label out of
the changelog.

Publish the gem only after the merge of this pull request. The `CI` workflow must run on the merge commit, so do not
put a marker such as `[skip ci]` into the title of the pull request.

#### Publishing a release

The `Release` workflow (`.github/workflows/release.yml`) publishes the gem. It starts only when you start it: a merge
into `main` publishes nothing. One run does these steps, in this order:

1. It does the checks of the table below.
2. It builds the gem with `gem build --strict` and examines the files of the built gem.
3. It pushes the gem to RubyGems.
4. It makes the annotated tag `0.3.0` on the commit of the gem.
5. It publishes the GitHub release, with the notes from the `CHANGELOG.md` file. It attaches the gem file and the
   SHA-256 and SHA-512 checksums of that file. It marks the release of a version with a letter, such as `0.3.0.rc1`,
   as a pre-release.

The push to RubyGems is the only step that you cannot undo. You can yank a version, but RubyGems does not accept the
same version number again. Thus each check runs before the push, and the tag and the GitHub release come after it.

To publish the version:

1. Merge the pull request of the release. Wait until the `CI` run of the merge commit on `main` is green.
2. On GitHub, open the `Actions` tab, select the `Release` workflow, and push the `Run workflow` button.
3. Keep `main` as the branch. Enter the version as the `lib/shrine/plugins/aws_lambda/version.rb` file has it. The
   workflow ignores a `v` before the number.
4. Push the green `Run workflow` button. The run has three jobs: `Verify and build`, `Publish to RubyGems` and
   `Tag and publish the GitHub release`.
5. Look for the new version on the [RubyGems page](https://rubygems.org/gems/shrine-aws-lambda) of the gem and on the
   [Releases page](https://github.com/texpert/shrine-aws-lambda/releases).

The [GitHub CLI] can start the workflow too:

```bash
$ gh workflow run release.yml --repo texpert/shrine-aws-lambda --ref main -f version=0.3.0
```

When a check fails, the workflow has published nothing and has made no tag. Correct the cause and start the workflow
again.

| Message of the failed run | Cause | Correction |
| --- | --- | --- |
| `is not a valid gem version` | The version that you entered is not a version number | Enter the correct version |
| `A release must start from main` | The run was on another branch | Start the workflow on `main` |
| `is not the version of the gemspec` | The version that you entered is not the version of the `version.rb` file | Enter the version of the file, or merge a release pull request that sets the version |
| `The tag ... already exists`, or `RubyGems already has ...` | This version was released before | Set a new version in a new release pull request |
| `ci.yml has no successful run` | The `CI` run of the commit failed, has not completed, or did not start | Wait for the run, or correct the failure and release from the new commit |
| `No release notes` | The `CHANGELOG.md` file has no section for the version, and no commit came after the last tag | Add the section |
| `gem build` fails | RubyGems has a warning about the gemspec | Correct the gemspec |
| `... is not in the gem`, `The gem contains test files`, or `The gem contains files that can hold a credential` | The file list of the gemspec is wrong | Correct `gem.files` in the gemspec |

If a job fails after the push to RubyGems, the gem is public, but the tag or the GitHub release is missing. Do not
start the workflow again, because it stops at the check `RubyGems already has ...`. Complete the release from the files
of the failed run instead:

1. Find the ID of the failed run (`databaseId`) and the commit of the published gem (`headSha`):

   ```bash
   $ gh run list --repo texpert/shrine-aws-lambda --workflow release.yml --json databaseId,headSha,createdAt,conclusion
   ```

2. Download the gem file, its checksums and the release notes into the `pkg/` folder, which `git` ignores:

   ```bash
   $ gh run download <run ID> --repo texpert/shrine-aws-lambda --name release --dir pkg
   ```

3. Look for the tag on GitHub. If the first command below prints a line, the workflow made the tag: go to step 4. If
   not, make the tag on the commit of the published gem:

   ```bash
   $ git ls-remote --tags origin 0.3.0
   $ git fetch origin main
   $ git tag -a 0.3.0 -m 'Release 0.3.0' <commit>
   $ git push origin 0.3.0
   ```

4. Publish the GitHub release. For a version with a letter, such as `0.3.0.rc1`, add the flag `--prerelease`:

   ```bash
   $ gh release create 0.3.0 --verify-tag --title 'Release 0.3.0' --notes-file pkg/RELEASE_NOTES.md \
       pkg/shrine-aws-lambda-0.3.0.gem pkg/shrine-aws-lambda-0.3.0.gem.sha256 pkg/shrine-aws-lambda-0.3.0.gem.sha512
   ```

#### RubyGems trusted publisher

The workflow uses no RubyGems key from a secret. It signs in to RubyGems as a [trusted publisher]: RubyGems accepts
the identity token of a run of the `release.yml` file in this repository, and gives the run a key that is valid for a
short time.

The gem has one trusted publisher on rubygems.org, on the `Trusted publishers` page of the gem. It has these values:

- Repository owner: `texpert`
- Repository name: `shrine-aws-lambda`
- Workflow filename: `release.yml`
- Environment: empty

If you change the name of the workflow file or of the repository, or if you give the job `Publish to RubyGems` a GitHub
environment, change the trusted publisher to agree. If not, RubyGems refuses the push.

#### Adding a gem owner

```bash
$ gem owner shrine-aws-lambda -a friend@example.com
```

#### Releasing manually

Use this procedure only when GitHub Actions is not available or when the workflow is broken. To complete a release that
failed after the push to RubyGems, follow the end of the section "Publishing a release" instead.

You must be an owner of the gem on RubyGems. Sign in to RubyGems with `$ gem signin` first. The gemspec sets
`rubygems_mfa_required`, so `gem push` asks for a one-time code.

Start after the merge of the release pull request, when the `CI` run of the merge commit is green.

1. Build the gem from a clean `main` branch. `git status` must show no change, because `gem build` takes the files as
   they are on the disk:

   ```bash
   $ git checkout main
   $ git pull
   $ git status
   $ gem build shrine-aws-lambda.gemspec --strict
   ```

   `--strict` needs RubyGems 4 or later. An older version, such as the one of the Ruby in `.tool-versions`, refuses the
   development dependencies of the gemspec, which have no upper limit. `$ gem --version` shows your version, and
   `$ gem update --system` installs the newest one.

   The `.gitignore` file keeps the built `shrine-aws-lambda-0.3.0.gem` file out of the `git` tree.

2. Examine the files of the gem, then push it. The gem must hold six files: `CHANGELOG.md`, `LICENSE`, `README.md`, the
   gemspec and the two files of `lib/`:

   ```bash
   $ gem specification shrine-aws-lambda-0.3.0.gem files
   $ gem push shrine-aws-lambda-0.3.0.gem
   ```

3. Make the annotated tag and push it:

   ```bash
   $ git tag -a 0.3.0 -m 'Release 0.3.0'
   $ git push origin 0.3.0
   ```

4. Publish the GitHub release. The `notes.md` file holds the section of the version from the `CHANGELOG.md` file. For a
   version with a letter, such as `0.3.0.rc1`, add the flag `--prerelease`:

   ```bash
   $ gh release create 0.3.0 --title 'Release 0.3.0' --notes-file notes.md shrine-aws-lambda-0.3.0.gem
   ```

   Then remove the local gem file.


## Inspiration

I want to thank [Janko Marohnić][Janko] for the awesome [Shrine] gem and, also, for guiding me to look at his  
implementation of a similar plugin - [Shrine-Transloadit].

Also thanks goes to [Tim Uckun] for providing a link to the [article about resizing images on the fly][AWS blog 
article], which pointed me to use the [Sharp] library for image resizing.

## License

[MIT](/LICENSE)

[Amazon]: https://www.amazon.com
[Amazon Web Services]: https://aws.amazon.com
[AWS blog article]: https://aws.amazon.com/blogs/compute/resize-images-on-the-fly-with-amazon-s3-aws-lambda-and-amazon-api-gateway/
[AWS Lambda]: https://aws.amazon.com/lambda
[AWS Lambda permissions]: https://docs.aws.amazon.com/lambda/latest/dg/intro-permission-model.html
[AWS profiles]: https://docs.aws.amazon.com/cli/latest/userguide/cli-multiple-profiles.html
[asdf]: https://asdf-vm.com
[AWS S3]: https://aws.amazon.com/s3/
[GitHub CLI]: https://cli.github.com
[Janko]: https://github.com/janko-m
[lambda-image-resize]: https://github.com/texpert/lambda-image-resize.js
[mise]: https://mise.jdx.dev
[ngrok-wrapper]: https://github.com/texpert/ngrok-wrapper
[Rails]: http://rubyonrails.org
[Roda]: http://roda.jeremyevans.net
[Sharp]: https://github.com/lovell/sharp
[Shrine]: https://github.com/janko-m/shrine
[Shrine backgrounding plugin]: http://shrinerb.com/rdoc/classes/Shrine/Plugins/Backgrounding.html
[Shrine-Transloadit]: https://github.com/janko-m/shrine-transloadit
[Shrine upload_options plugin]: http://shrinerb.com/rdoc/classes/Shrine/Plugins/UploadOptions.html
[Shrine versions plugin]: http://shrinerb.com/rdoc/classes/Shrine/Plugins/Versions.html
[Tim Uckun]: https://github.com/timuckun
[trusted publisher]: https://guides.rubygems.org/trusted-publishing/
