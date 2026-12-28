# Changelog

## [Unreleased](https://github.com/texpert/shrine-aws-lambda/tree/HEAD)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/v0.2.1...HEAD)

**Breaking changes:**

- The gem needs Ruby 3.3 or later and Shrine 3.11 or later [\#6](https://github.com/texpert/shrine-aws-lambda/pull/6) ([texpert](https://github.com/texpert))
- The plugin needs the new option `signing_secret`, a `String` that is not empty, in each `plugin :aws_lambda` call. It derives the signing key of a Lambda callback request from this secret, and no longer stores the key in the record. The application refuses the result of a function that started before the upgrade. The record of such a function keeps its cached file: call `lambda_process` for it again [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- A callback URL can have 2,048 bytes at most. The plugin refuses a Lambda callback request for a longer URL [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- The plugin raises an error for a `callback_url` option that is empty or false, which it accepted before [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- A Lambda function of your own must return the attributes `record`, `name`, `file` and `callback_url` of the context of its payload. The plugin refuses a result that lacks one of them [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- The instance method `lambda_process` of the attacher no longer saves the record, and it returns nil. Call it after the save of the record. It raises an error, and starts no function, when the record in the database does not hold the file of the attacher. The class method `Shrine::Attacher.lambda_process` still returns the attacher [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- `lambda_save` stores the file data in the form that the attacher of the record writes, and no longer the hashes of the Lambda result. A file thus keeps only its `id`, its `storage` and its `metadata`, and its `derivatives` when the uploader has the `derivatives` plugin. With the option `versions_compatibility` of that plugin, the record gets a result with versions in the derivatives format. The `original` version is then the file, and the other versions are its derivatives [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- The metadata field `key` of a file is reserved for the signing key. `lambda_save` now removes this field from each file of the Lambda result. An application or a function that stores a value of its own in this field must use another name [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- `lambda_save` saves the record inside the transaction of Shrine's `atomic_persist`. `raise ActiveRecord::Rollback` in an `after_save` callback thus no longer rolls the save back, as in the promotion of Shrine. For an Active Record record that is not in the database, `lambda_save` now raises `ActiveRecord::RecordNotFound`, where it returned true [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- The plugin no longer sets the option `backgrounding_promote` of the uploader, which Shrine 3 does not read. An application that passed this option to `promote_block` must set a promote block of its own [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))

**Fixed bugs:**

- Refuse a Lambda callback request that is signed with the string `key`, which the plugin accepted for a record with no signing key [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Refuse a Lambda callback request that is signed with a key from the metadata of the file. A visitor could send such a key with the cached file data. The JSON of the record also showed the key of the plugin [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Refuse a Lambda callback request with no `Authorization` header or a malformed one, where `lambda_authorize` raised an error [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Store only the file data of the original file when the Lambda result has no versions. A record that holds a `{ context, original }` hash from an earlier release of the gem still does not load. To repair it, write the hash of `original` into its data attribute [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Store the other versions when the Lambda result has `null` in the place of a version that the function could not make [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Accept a Lambda callback request that arrives soon after the invocation. The record did not have the signing key at that time [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Support a data column with the type `json` or `jsonb` in `lambda_authorize` and `lambda_save` [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Find and save the record of a Sequel model, also in an application without Active Record [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Keep a new attachment that the user stored before `lambda_save` saves the result of the old file. `lambda_save` then returns false, also after a reload or a lock of the record in the endpoint [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Return the stored file from the attacher and the record after `lambda_save`, and not the cached file [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Correct the `README.md` example that sets the storages of the assembly: it called a method that does not exist [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Correct the uploader example of `README.md`. Its list of image types had `image/webm` in place of `image/webp`, so a WebP image got no versions [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Accept the callback request when the uploader overrides `callbackURL` in the assembly, where `lambda_authorize` refused each such request [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Refuse a Lambda callback request with a malformed body, where `lambda_authorize` raised an error [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Keep the `storages` hash that the uploader returns in the assembly as it is. The plugin wrote the upload options of a file into this hash, so the function could get them again with the next file [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Set a known option of the plugin that has the value false. The plugin dropped such an option, and the log said that the plugin does not support it [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Check the signature of a Lambda callback request before the plugin reads the class and the record of its context. A request with a wrong signature raised an error when its context named an unknown class, attachment or record [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Keep the cached file in the record when Shrine cannot load the file data of the Lambda result, or when that data holds no file. `lambda_save` then raises `Shrine::Error` before the save. It also raises this error for data that the record cannot load again. An example is a derivative in a JSON `String` whose id is a number [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Raise an error in `lambda_process`, and start no function, for a callback URL that `lambda_authorize` cannot accept. Such a URL is not an HTTP or HTTPS URL with a host, or it has more than 2,048 bytes. The plugin also cannot sign for some queries, for example `?a=1&&b=2`. Without this error, the function works, and the application loses its result [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Read a `String` key as the `Symbol` key of the same name, in the hash that `lambda_process_versions` returns and in each of its storage hashes. With the `String` key `callbackURL` or `storages`, the payload held the attribute two times, and the application lost the result. The plugin raised an error for the `String` key `function` [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Leave each version of the Lambda result in its own hash in `lambda_save`. The method wrote each version into the hash of the first version [\#11](https://github.com/texpert/shrine-aws-lambda/pull/11) ([texpert](https://github.com/texpert))
- Correct the changelog link that the page of the gem on RubyGems shows, and the licence link of `README.md` [\#10](https://github.com/texpert/shrine-aws-lambda/pull/10) ([texpert](https://github.com/texpert))

**Merged pull requests:**

- Add the `Release` workflow, which publishes a version of the gem on RubyGems as a trusted publisher and then makes the tag and the GitHub release. A tag of a new version has no `v` before the number [\#10](https://github.com/texpert/shrine-aws-lambda/pull/10) ([texpert](https://github.com/texpert))
- Add CI workflows that run the lint, the audit of the gems, and the specs on Ruby 3.3 to 4.1, on the development version of Ruby and on the lowest Shrine version, and add binstubs for these checks [\#8](https://github.com/texpert/shrine-aws-lambda/pull/8) ([texpert](https://github.com/texpert))
- Add `AGENTS.md` with the rules for coding agents, and prepare a release in a pull request [\#7](https://github.com/texpert/shrine-aws-lambda/pull/7) ([texpert](https://github.com/texpert))

## [v0.2.1](https://github.com/texpert/shrine-aws-lambda/tree/v0.2.1) (2023-05-15)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/v0.2.0...v0.2.1)

**Merged pull requests:**

- Fix generate\_location method call to be Shrine 3.x and Ruby 3.x compliant [\#5](https://github.com/texpert/shrine-aws-lambda/pull/5) ([texpert](https://github.com/texpert))
- Bump asdf Ruby to 2.7.8, use bundler 2.3.26 [\#4](https://github.com/texpert/shrine-aws-lambda/pull/4) ([texpert](https://github.com/texpert))

## [v0.2.0](https://github.com/texpert/shrine-aws-lambda/tree/v0.2.0) (2022-08-27)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/v0.1.2...v0.2.0)

**Merged pull requests:**

- Upgrade to work with Shrine version 3 [\#3](https://github.com/texpert/shrine-aws-lambda/pull/3) ([texpert](https://github.com/texpert))

## [v0.1.2](https://github.com/texpert/shrine-aws-lambda/tree/v0.1.2) (2022-07-03)

[Full Changelog](https://github.com/texpert/shrine-aws-lambda/compare/88f53efc0436de444f438d36b8a831b4013f5778...v0.1.2)

**Merged pull requests:**

- Initial, compatible with shrine-lambda, release [\#1](https://github.com/texpert/shrine-aws-lambda/pull/1) ([texpert](https://github.com/texpert))
