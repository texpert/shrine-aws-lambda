# frozen_string_literal: true

require 'aws-sdk-lambda'
require 'openssl'
require 'shrine'

class Shrine
  module Plugins
    module AwsLambda
      SETTINGS = { access_key_id:     :optional,
                   callback_url:      :required,
                   convert_params:    :optional,
                   endpoint:          :optional,
                   log_formatter:     :optional,
                   log_level:         :optional,
                   logger:            :optional,
                   profile:           :optional,
                   region:            :optional,
                   retry_limit:       :optional,
                   secret_access_key: :optional,
                   session_token:     :optional,
                   signing_secret:    :required,
                   stub_responses:    :optional,
                   validate_params:   :optional }.freeze

      class Error < Shrine::Error
      end

      # The size of the longest callback URL that `lambda_authorize` accepts, in bytes.
      CALLBACK_URL_LIMIT = 2048

      # Copies each known option of the hash into the options of the uploader, unless its value is nil. A nil value
      # thus does not replace the value of an earlier call. With a logger, the method logs each key of the hash that
      # is no known option.
      #
      # The plugin starts no Lambda function by itself. The application sets a promote block that starts
      # `lambda_process` in a background job (`README.md`, "Backgrounding").
      def self.configure(uploader, settings = {})
        SETTINGS.each do |key, value|
          missing = value == :required && missing_option?(settings[key])
          raise Error, "The :#{key} option is required for Lambda plugin" if missing

          option = settings.delete(key)
          uploader.opts[key] = option unless option.nil?
        end
        # The plugin accepts only a `String` as the secret. For a value such as a `Symbol` or a number, the key
        # derivation raises `TypeError` in each job and in each callback.
        secret = uploader.opts[:signing_secret]
        raise Error, 'The :signing_secret option of the Lambda plugin must be a String' unless secret.is_a?(String)

        return unless logger

        settings.each_key do |key|
          logger.info "The :#{key} option is not supported by the Lambda plugin"
        end
      end

      # An empty `signing_secret` gives a signing key that a visitor can compute. An empty `callback_url` gives the
      # function no URL for its result.
      def self.missing_option?(value)
        !value || value.to_s.empty?
      end

      def self.logger
        return @logger if defined?(@logger)

        @logger = if Shrine.respond_to?(:logger)
                    Shrine.logger
                  elsif uploader.respond_to?(:logger)
                    uploader.logger
                  end
      end

      # The key that the Lambda function signs its request with. The record does not hold it. `lambda_process` and
      # `lambda_authorize` derive it from the `signing_secret` option and from the context of the function. The
      # context names the class and the primary key of the record, the attachment name, and the storage and the id of
      # the cached file.
      #
      # An uploader class gets a copy of the options of `Shrine` when the application defines it. A class from before
      # the load of the plugin thus has no copy of the secret, and the method then reads the option of `Shrine`.
      #
      # `JSON.generate` writes the message of the key. `to_json` can give another text when Active Support is loaded,
      # for example an escape for `&`. The job and the endpoint must derive the same key in each process.
      def self.signing_key(shrine_class, context)
        secret = shrine_class.opts[:signing_secret] || Shrine.opts[:signing_secret]
        message = JSON.generate([*context['record'], context['name'], *context['file']])
        OpenSSL::HMAC.hexdigest('SHA256', secret, message)
      end

      # Loads the backgrounding plugin, so that the application can set a promote block.
      def self.load_dependencies(uploader, _opts = {})
        uploader.plugin :backgrounding
      end

      module AttacherClassMethods
        # Loads the attacher from the data, and triggers its instance AWS Lambda
        # processing method. Intended to be used in a background job.
        # @param [Symbol, String, nil] server the server of a Sequel record that is not on the default server, for
        #   example its shard
        # rubocop:disable-next Metrics/ParameterLists
        def lambda_process(attacher_class, record_class, record_id, name, file_data, server: nil)
          attacher_class = Object.const_get(attacher_class)
          record         = find_record(Object.const_get(record_class), record_id, server)

          attacher = attacher_class.retrieve(model: record, name: name, file: file_data)
          attacher.lambda_process
          attacher
        end

        # Parses the body of the request that the Lambda function sends to the callback URL. Derives the signing key
        # from the `signing_secret` option and from the context of the request. Calculates the signature of the
        # request with this key, and compares it with the signature that the request has.
        #
        # Only after this check, it reads the class and the record that the context names, and loads the Shrine
        # Attacher. A request with a wrong signature thus reads no constant and no record.
        #
        # If the signatures are equal and the record still holds the file that the function got, it returns the
        # attacher and the parsed result. Else it returns false.
        # @param [Hash] headers from the Lambda request
        # @option headers [String] 'User-Agent' The AWS Lambda function user agent
        # @option headers [String] 'Content-Type' 'application/json'
        # @option headers [String] 'Host'
        # @option headers [String] 'X-Amz-Date' The date and time of the signature
        # @option headers [String] 'Authorization' The AWS authorization string
        # @param [String] body of the Lambda request
        # @return [Array] Shrine Attacher and the Lambda result (the request body parsed to a hash) if signature in
        #   received headers matches locally computed AWS signature
        # @return [false] if the signature in the headers is not the signature that the method calculates. The method
        #   also returns false for a body that does not have the format of a Lambda result. It does the same if the
        #   record does not hold the file that the function got.
        # @raise the error of the model if the record of a correctly signed request does not exist, for example
        #   because the user deleted it
        def lambda_authorize(headers, body)
          result = parse_result(body)
          return false unless result

          context = result['context']
          signing_key = context_signing_key(context)
          return false unless signing_key && signature_matched?(signing_key, headers, body, context['callback_url'])

          attacher = context_attacher(context)
          holds_file?(attacher, context['file']) && [attacher, result]
        end

        # `lambda_process` calls this method before it starts the function. The function signs its request for the
        # callback URL, and `lambda_authorize` calculates the same signature. The method thus signs an empty request
        # for the URL, with a key and a date of its own.
        # @param [Object] url the callback URL, in the form that the context of the function holds
        # @return [Boolean] false if `lambda_authorize` refuses each request for this callback URL. It refuses a value
        #   that is not an HTTP URL with a host, or that has more than 2,048 bytes. It also refuses a URL whose query
        #   the signer cannot sort.
        def lambda_callback_url?(url)
          return false unless http_url?(url)

          signer = build_signer(%w[id 20200101 region service], 'key')
          !calculate_signature(signer, '20200101T000000Z', '', url).nil?
        end

        private

        # The function sends JSON in UTF-8. `JSON.parse` keeps a byte sequence that is not valid UTF-8, and Ruby
        # raises an error when it uses such a string. The method thus refuses such a body.
        # @return [Hash, nil] the parsed body, or nil if the body does not have the format of a Lambda result
        def parse_result(body)
          text = body.to_s.dup.force_encoding(Encoding::UTF_8)
          result = JSON.parse(text) if text.valid_encoding?
          result if result.is_a?(Hash) && valid_context?(result['context'])
        rescue JSON::ParserError
          nil
        end

        def valid_context?(context)
          return false unless context.is_a?(Hash) && context['name'].is_a?(String)
          return false unless pair?(context['record']) && context['record'].first.is_a?(String)
          return false unless pair?(context['file']) && context['file'].all?(String)

          server_name?(context['server']) && http_url?(context['callback_url'])
        end

        # The context of a Sequel record on another server than the default one names that server.
        # @return [Boolean] true for the name of a server, and for a context with no server
        def server_name?(server)
          server.nil? || server.is_a?(String)
        end

        def pair?(value)
          value.is_a?(Array) && value.size == 2
        end

        # `JSON.parse` can give a value that `JSON.generate` refuses: one half of a surrogate pair, or a number that is
        # too large for a `Float`. `lambda_process` cannot send such a value, so the request is not from the function.
        # @return [String, nil] the signing key, or nil if the context holds such a value
        def context_signing_key(context)
          AwsLambda.signing_key(shrine_class, context)
        rescue JSON::GeneratorError
          nil
        end

        # The function signs the URL that `lambda_process` sent. An uploader can override this URL, so the context holds
        # it.
        #
        # The URL comes from a request that is not authorised yet. The signer needs much time for a long path: its time
        # can grow with the square of the number of path segments. Thus the method refuses a long URL.
        def http_url?(url)
          return false unless url.is_a?(String) && url.bytesize <= CALLBACK_URL_LIMIT

          uri = URI.parse(url)
          uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
        rescue URI::Error
          false
        end

        # The signature of the request is correct here, so the context is the one that `lambda_process` sent.
        # @return [Shrine::Attacher] the attacher that the context names
        # @raise the error of the model if the record does not exist
        def context_attacher(context)
          class_name, id = context['record']
          find_record(Object.const_get(class_name), id, context['server']).__send__(:"#{context['name']}_attacher")
        end

        # A request is valid only while the record holds the file that the function got.
        def holds_file?(attacher, file_data)
          file = attacher.file
          file.is_a?(Shrine::UploadedFile) && [file.storage_key.to_s, file.id] == file_data
        end

        # A Sequel model finds a record by its primary key with `with_pk!`: its `find` method takes a filter.
        #
        # With the `caching` or the `static_cache` plugin of Sequel, `with_pk!` reads the cache of the model. Both
        # plugins give the model class the method `cache_get_pk`. For such a class, `find_record` does not call
        # `with_pk!`. It reads the row through the dataset of the model, which does not read the cache. The key of
        # that read has the primary key columns and the table name of `record_class`, with the values of `id`.
        #
        # The read through the dataset calls no lookup method of the model, such as `with_pk!` or
        # `primary_key_lookup`. The application or another plugin can define such a method. For example, the plugin
        # `primary_key_lookup_check_values` of Sequel does not convert the type of `id` for such a class.
        #
        # The lookup of a model with an async dataset returns a proxy of its result, and Ruby reads each proxy as
        # true. `with_pk!` thus raises no error for a row that is not there. The proxy sends a call of `nil?` to its
        # result, so `nil?` tells that the proxy holds no record.
        #
        # Sequel sends a read to the `:read_only` server of a database that has one. That server can be a replica,
        # which can hold an older row than the default server. For such a database, `find_record` also reads the row
        # through the dataset of the model, on the default server.
        #
        # For any other class, `find_record` calls `with_pk!`. A `with_pk!` of the application that has a cache of
        # its own can thus return an older record.
        #
        # The record of a Sequel model can be on another server than the default one, for example on a shard of the
        # `sharding` plugin. The job or the context of the function then names that server. `find_record` reads such a
        # row through the dataset of the model on that server.
        # @raise [Sequel::NoMatchingRow] if the table of a Sequel model does not hold the row
        def find_record(record_class, id, server = nil)
          return record_class.find(id) unless record_class.respond_to?(:with_pk!)

          dataset = lookup_dataset(record_class, server)
          record = if dataset
                     dataset.first!(record_class.qualified_primary_key_hash(id))
                   else
                     record_class.with_pk!(id)
                   end
          raise ::Sequel::NoMatchingRow, record_class.dataset if record.nil?

          record
        end

        # `server?` of a Sequel dataset keeps the server that the dataset of the model names.
        # @return [Sequel::Dataset, nil] the dataset that `find_record` reads the row through, or nil if `find_record`
        #   calls `with_pk!`
        def lookup_dataset(record_class, server)
          return record_class.dataset.server(server.to_sym) if server
          return unless record_class.respond_to?(:cache_get_pk) || record_class.db.servers.include?(:read_only)

          record_class.dataset.server?(:default)
        end

        def signature_matched?(signing_key, headers, body, url)
          incoming_auth_header = auth_header_hash(headers['Authorization'])
          credential = incoming_auth_header['Credential'].to_s.split('/')
          return false unless credential.size == 5 && credential.none?(&:empty?)

          signer = build_signer(credential, signing_key, binary(headers['x-amz-security-token']))
          calculated_signature = calculate_signature(signer, binary(headers['X-Amz-Date']), body, url)
          return false unless calculated_signature

          # The time of this comparison does not depend on the number of equal bytes.
          OpenSSL.secure_compare(incoming_auth_header['Signature'].to_s, calculated_signature)
        end

        # The date and the URL come from a request that is not authorised yet. The signer writes the date into its
        # `Authorization` header, so a split of that header can lose the signature. The method thus reads the
        # signature at the end of the header. The signer raises `ArgumentError` for a query that it cannot sort.
        # @return [String, nil] the signature of the request, or nil if the signer cannot sign the request
        def calculate_signature(signer, date, body, url)
          signature = signer.sign_request(http_method: 'PUT',
                                          url:         url,
                                          headers:     { 'X-Amz-Date' => date },
                                          body:        body)
          signature.headers['authorization'][/Signature=(\h+)\z/, 1]
        rescue ArgumentError
          nil
        end

        def build_signer(headers, secret_access_key, security_token = nil)
          Aws::Sigv4::Signer.new(
            service:               headers[3],
            region:                headers[2],
            access_key_id:         headers[0],
            secret_access_key:     secret_access_key,
            session_token:         security_token,
            apply_checksum_header: false,
            unsigned_headers:      %w[content-length user-agent x-amzn-trace-id]
          )
        end

        # @param [String, nil] header is the `Authorization` header string
        # @return [Hash] the `Authorization` header string transformed into a Hash, without its incomplete parts
        def auth_header_hash(header)
          binary(header).to_s.split(/ |, |=/).drop(1).each_slice(2).select { |pair| pair.size == 2 }.to_h
        end

        # A header value of a request that is not authorised yet can have any byte and any encoding. The plugin
        # splits the value, and the signer joins it with ASCII text and with the other header values. A binary
        # `String` raises no encoding error in these two steps.
        # @return [String, nil] a binary copy of the header value, or nil if the request has no such header
        def binary(value)
          value&.to_s&.b
        end
      end

      module AttacherMethods
        # Starts the AWS Lambda processing that the method `lambda_process_versions` of the uploader defines. First,
        # it raises an error if the Lambda function of that method is not available.
        #
        # Derives a signing key from the `signing_secret` option, and passes the key to the Lambda function for
        # signing the request. The key goes into the metadata of the cached file in the payload only. The record does
        # not get it, and this method does not save the record.
        #
        # The `context` attribute of the payload holds the class name and the primary key of the DB record, and the
        # attachment name. It also holds the storage and the id of the cached file, the attacher class name and the
        # callback URL. For a Sequel record on another server than the default one, it holds the name of that server
        # too. The payload also holds the cached file hash object and the generated path.
        #
        # After the AWS Lambda function invocation, a `Shrine::Error` will be raised if the response is containing
        # errors. No more response analysis is performed, because Lambda is invoked asynchronously (note the
        # `invocation_type`: 'Event' in the `invoke` call). The results will be sent by Lambda by HTTP requests to
        # the callback URL.
        # @return [nil]
        # @raise [Shrine::Error] before the invocation, if `lambda_authorize` refuses each request for the callback
        #   URL. Without this error, the function works and the application then refuses its result.
        # @raise [Shrine::Error] before the invocation, if the record in the database does not hold the file of the
        #   attacher. An example is an assignment that is not saved. Call the method after the database commits the
        #   save of the record.
        # @raise [Shrine::Error] before the invocation, if the `static_cache` plugin of Sequel makes the model of the
        #   record refuse each save. The default options of `static_cache` have this effect.
        # @raise [Shrine::Error] before the invocation, if the `storages` of the assembly do not hold the storage of
        #   the cached file. The same applies to the target storage when the function copies the original file, and
        #   to the storage of each version.
        # @raise the error of the model, before the invocation, if the record is not in the database
        def lambda_process
          cached_file = copy_of_cached_file
          assembly = lambda_assembly(cached_file)
          function = assembly.delete(:function)
          raise Error, 'No Lambda function specified!' unless function
          raise Error, "Function #{function} not available on Lambda!" unless function_available?(function)

          assembly[:context] = lambda_context(cached_file, assembly[:callbackURL])
          # The message does not hold the URL, which can hold a secret of the application.
          unless self.class.lambda_callback_url?(assembly[:context]['callback_url'])
            raise Error, 'The callback URL is not valid: `lambda_authorize` refuses each request for it!'
          end

          raise Error, 'The model refuses each save, so it cannot store the result!' if lambda_model_refuses_saves?
          raise Error, 'The record in the database does not hold this file!' unless lambda_record_holds?(cached_file)

          prepare_assembly(assembly, cached_file, context)

          response = lambda_client.invoke(function_name:   function,
                                          invocation_type: 'Event',
                                          payload:         assembly.to_json)
          raise Error, "#{response.function_error}: #{response.payload.read}" if response.function_error
        end

        # The endpoint calls this method with the `result` hash, after `lambda_authorize` accepted the request. The
        # result holds an array with the data hash of each version, or the data hash of one file. The function sends
        # one file when it made no versions and only copied the original file to the target storage.
        #
        # Loads the file data of the result into a copy of the attacher. Deletes the signing key from the metadata of
        # each file of that copy. A file that the copy loads from a hash shares its metadata hash with `result`, so
        # that hash of `result` loses the key too. Converts the data of the copy to the format of the column: a JSON
        # string, or a hash for a `json` or `jsonb` column. Writes it into the `attribute` of the record of the
        # attacher.
        #
        # Saves the record without validation, through the `activerecord` or the `sequel` plugin of Shrine. After a
        # successful save, loads the attachment again, so that the attacher returns the stored file. A record whose
        # own attacher is another object can still return the cached file.
        # @param [Hash] result
        # @return [Object] a truthy value after a successful save, else false or nil. The method returns false if the
        #   attachment in the database changed after the attacher loaded it. It also returns false if the record in
        #   the database does not hold the file that the context of the result names. The result then belongs to
        #   another file, so the method does not store it. The method makes both comparisons under the lock that
        #   Shrine's `atomic_persist` takes on the row of the record. `README.md`, "Limits", names the models for which
        #   another process can save an attachment between these comparisons and the write. The method can then
        #   store the result over that attachment.
        # @raise [Shrine::Error] if the attacher cannot load the file data of the result, or if that data holds no
        #   file. The method also raises this error if the attacher cannot return the data that it loaded, for example
        #   for derivatives that are one file. The same applies to data with a value that JSON cannot hold, and to
        #   data whose JSON form the attacher cannot load. In each of these cases, the record keeps its cached file.
        # @raise the error of the model if the record no longer exists. If the record of a Sequel model with an async
        #   dataset no longer exists, the method raises `NoMethodError` instead. A Sequel model also raises an error
        #   when one of its hooks stops the save, unless the application changed `raise_on_save_failure`.
        def lambda_save(result)
          column_value = loaded_result(result).column_data
          saved = lambda_uncached do
            atomic_persist(**lambda_reload_option) do |stored|
              holds = lambda_holds_context_file?(stored, result)
              raise Shrine::AttachmentChanged, 'attachment has changed' unless holds

              record.__send__(:"#{attribute}=", column_value)
            end
          end
          reload if saved
          saved
        rescue Shrine::AttachmentChanged
          false
        end

        private

        # `atomic_persist` compares the file in the database with the file of the attacher. A reload or a lock of the
        # record also reloads its attacher, which then holds the file of the database. That test thus cannot find a
        # change of the attachment from before the reload. The method compares the file in the database with the
        # file that the function got, which the context of the result names.
        #
        # An application can call `lambda_save` with a result that has no context, or a context that names no file.
        # Only the test of `atomic_persist` applies to such a result.
        # @param [Shrine::Attacher] stored the attacher that `atomic_persist` loads from the record in the database
        # @return [Boolean] false if the context names a file that the record in the database does not hold
        def lambda_holds_context_file?(stored, result)
          context = result['context']
          return true unless context.is_a?(Hash) && context.key?('file')

          self.class.__send__(:holds_file?, stored, context['file'])
        end

        # Shrine starts the transaction of `atomic_persist` on the default server of a Sequel database. The dataset
        # of a record can name another server, for example with the `sharding` plugin of Sequel. The lock of the row
        # then ends with its `SELECT`, and the check and the write are not atomic. For such a record, the method
        # thus gives `atomic_persist` a reload that locks the row in a transaction on the server of the record.
        # @return [Hash] the `reload` option for `atomic_persist`, or an empty hash for any other record
        def lambda_reload_option
          server = lambda_record_server
          return {} unless server

          { reload: ->(&block) { record.db.transaction(server: server) { block.call(record.dup.lock!) } } }
        end

        # The function returns the context with its result. The plugin derives the signing key from the record, the
        # attachment name and the file that the context names. `lambda_authorize` can thus check the signature before
        # it reads the record.
        #
        # The method returns each value in the form that the function gets. `to_json` can write a value in another
        # form than `JSON.generate` does, for example the `Time` of a primary key. The endpoint derives the key from
        # the form that the function returns.
        def lambda_context(cached_file, callback_url)
          context = { 'record'       => [record.class.name, lambda_record_id],
                      'name'         => name.to_s,
                      'file'         => [cached_file.storage_key.to_s, cached_file.id],
                      'shrine_class' => self.class.name,
                      'callback_url' => callback_url }
          server = lambda_record_server
          context['server'] = server.to_s if server
          JSON.parse(context.to_json)
        end

        # @return [Object, nil] the server that the dataset of a Sequel record names, or nil for any other record
        def lambda_record_server
          record.this.opts[:server] if defined?(::Sequel::Model) && record.is_a?(::Sequel::Model)
        end

        # The primary key of a Sequel model can have a name other than `id`.
        def lambda_record_id
          record.class.respond_to?(:with_pk!) ? record.pk : record.id
        end

        # The signing key goes into a copy of the metadata hash. The file of the attacher thus never holds the key, and
        # a later save of the record cannot store it.
        def copy_of_cached_file
          cached_file = uploaded_file(file)
          uploaded_file(cached_file.data.merge('metadata' => cached_file.metadata.dup))
        end

        # The Lambda function sends the single file data hash in the `original` attribute of the result. Only this
        # hash is the data of the attachment: Shrine cannot load the result hash as one file.
        # @param [Hash] result
        # @return [Hash] the versions data hashes, or the single file data hash
        # @raise [Shrine::Error] if the result has no such hash, for example a result with only null versions
        def lambda_file_data(result)
          versions = result['versions']
          # The function can send null in the place of a version that it could not make. The method merges two or
          # more versions into a new hash, so each version hash of the result keeps only its own version.
          data = versions ? versions.compact.reduce(:merge) : result['original'] || result.except('context')
          raise Error, 'The Lambda result has no file data!' unless data.is_a?(Hash)

          data
        end

        # The attacher of the record must be able to load the data that the record gets. The method thus loads the
        # data into a copy of the attacher, and the record gets the data of that copy. The error comes before the
        # save, so the record keeps its cached file.
        #
        # The copy loads the data as the attacher does, and not as the uploader does. With the option
        # `versions_compatibility` of the `derivatives` plugin, only the attacher can load a hash of versions. The
        # copy has the options and the record of the attacher, and the attacher keeps its file.
        #
        # The function copies the metadata of the cached file, with the signing key, into the original file. Another
        # function can copy it into each file, so the method deletes the key from each file of the copy.
        #
        # A `json` column gets the data as a hash, and the model writes its JSON text only at the save. The method
        # thus writes the data with `JSON.generate` first, which refuses a value that JSON cannot hold.
        #
        # With the default column serializer of Shrine, the record reads its data again from that JSON text. A `json`
        # column gives the record the hash of that text. The attacher can load this JSON form in another way than it
        # loaded the result. For example, the first load accepts a derivative that the result holds as a JSON
        # `String`, also when its id is a number. The record gets that derivative as a JSON object, which the
        # `derivatives` plugin reads as a file only when its id is a `String`. The method thus also loads the JSON
        # form of the data into a second copy of the attacher.
        #
        # This test does not use a column serializer of the application. If such a serializer changes the data, the
        # record can load the data in another way than the test did.
        #
        # The message of an error of Shrine or of JSON can hold the data of the result, with the signing key. The method
        # thus raises the error of the plugin in place of each `StandardError` that is not an error of the plugin. The
        # new error holds the class of the first error in its message, and no text of that error. It has the backtrace
        # of the first error and no cause.
        # @return [Shrine::Attacher] the copy of the attacher, with the files of the result
        def loaded_result(result)
          loaded = dup
          loaded.load_data(lambda_file_data(result))
          files = lambda_uploaded_files([loaded.file, (loaded.derivatives if loaded.respond_to?(:derivatives))])
          raise Error, 'The Lambda result has no file data!' if files.empty?

          files.each { |file| file.metadata.delete('key') if file.metadata.is_a?(Hash) }
          dup.load_data(JSON.parse(JSON.generate(loaded.data)))
          loaded
        rescue Error
          raise
        rescue StandardError => e
          raise Error, "The file data of the Lambda result is not valid (#{e.class})", e.backtrace, cause: nil
        end

        # The `versions` and the `derivatives` plugins load a hash or an array. Such an object can hold other hashes
        # and arrays, and it can hold no file.
        #
        # An application can define methods in its attacher class. The `lambda_` prefix of the name makes a clash with
        # such a method less likely. After a clash, the method of the application replaces this one.
        # @return [Array<Shrine::UploadedFile>] each file that the object holds
        def lambda_uploaded_files(object)
          case object
          when Hash then object.each_value.flat_map { |value| lambda_uploaded_files(value) }
          when Array then object.flat_map { |value| lambda_uploaded_files(value) }
          when Shrine::UploadedFile then [object]
          else []
          end
        end

        # The default values have `Symbol` keys. A `String` key of the uploader, such as `'callbackURL'`, does not
        # replace the `Symbol` key of the same name in a merge. The payload then holds the attribute two times, and
        # the function reads the second one. The method thus changes each `String` key of the hash of the uploader
        # to a `Symbol`.
        #
        # Version 3 of the `json` gem raises an error for a payload that holds an attribute two times. The message of
        # that error holds the payload, with the signing key.
        # @return [Hash] the default values, with the values of `lambda_process_versions` of the uploader
        def lambda_assembly(cached_file)
          lambda_default_values.merge!(lambda_symbol_keys(store.lambda_process_versions(cached_file, context)))
        end

        # A `Hash` subclass such as the `HashWithIndifferentAccess` of Active Support holds each `Symbol` key as a
        # `String`, and its `transform_keys` returns such a hash. The `to_hash` or the `to_h` of another subclass can
        # return such a hash too. The method thus writes each entry that `each` gives into a new `Hash`.
        #
        # The method reads the entries with `each`, as `to_json` of Active Support does. The `each` of a subclass can
        # give entries that the hash does not hold itself. For example, an `InheritableOptions` of Active Support can
        # give the entries of its parent, and a method such as `merge!` does not read them.
        # @return [Object] a copy of the object. In the copy of a hash, each `String` key is a `Symbol`.
        def lambda_symbol_keys(object)
          return object.dup unless object.is_a?(Hash)

          object.each_with_object({}) { |(key, value), copy| copy[key.is_a?(String) ? key.to_sym : key] = value }
        end

        # The method copies the `storages` value of the uploader into a plain `Hash`. The name of a storage keeps its
        # class. JSON holds each name as a `String`. A value can thus hold one storage two times, with a `String` name
        # and with a `Symbol` name. The copy then holds the later entry only. This is the later entry in the order of
        # the read, and not always the value that the object returns for the name.
        #
        # A value with a `to_hash` method and no `transform_values` method is, for example, the settings object of an
        # application. The method reads the hash that `to_hash` of such a value returns. It reads nil and an `Array`
        # through `to_h`: nil gives no storage, and an `Array` must hold pairs of a name and a storage.
        #
        # A value that the method cannot read stays as it is, and `prepare_assembly` calls `transform_values` on it.
        # @return [Object] the copy, a plain `Hash`, of a value that the method reads. Another value stays as it is.
        def lambda_storages(storages)
          storages = storages.to_hash if !storages.respond_to?(:transform_values) && storages.respond_to?(:to_hash)
          storages = storages.to_h if storages.nil? || storages.is_a?(Array)
          reader = lambda_storages_reader(storages)
          return storages unless reader

          copy = {}
          storages.public_send(reader) do |name, storage|
            copy.delete_if { |other, _| other.to_s == name.to_s }
            copy[name] = storage
          end
          copy
        end

        # A value with a `to_hash` method is a hash, or acts as one, for example a delegator around a hash. The plugin
        # reads it with `each`, as `lambda_symbol_keys` does. The `transform_values` of such a delegator does not read
        # the entries that only `each` of its hash gives.
        #
        # Another value can have an `each_pair` method, for example a `Struct` or a `Concurrent::Map`. The `each` of a
        # `Struct` gives only its values, so the plugin reads such a value with `each_pair`.
        # @return [Symbol, nil] the method that gives each pair of a name and a storage, or nil for any other value
        def lambda_storages_reader(storages)
          return :each if storages.respond_to?(:to_hash) && storages.respond_to?(:each)

          :each_pair if storages.respond_to?(:each_pair)
        end

        # The function reads the storage of the cached file in `storages`. It reads the target storage there too when
        # it copies the original file, which it does only for a `copy_original` of true. Without such a storage, the
        # function fails after its start, and the job gets no error. JSON holds each name as a `String`.
        #
        # The function also stores each version in the storage that the version names. Without that storage, the
        # function sends no result, also not for the other versions.
        # @raise [Shrine::Error] if the storages do not hold one of these storages
        def lambda_check_storages(assembly, cached_file)
          needed = [cached_file.storage_key]
          needed << assembly[:target_storage] if assembly[:copy_original] == true
          needed.concat(lambda_version_storages(assembly[:versions]))
          held = assembly[:storages].keys.map(&:to_s)
          missing = needed.reject { |name| held.include?(name.to_s) }
          return if missing.empty?

          raise Error,
                "The storages of the assembly do not hold the storage #{missing.first.inspect}!"
        end

        # A version of the uploader is a hash, whose `storage` key can be a `Symbol` or a `String`.
        # @return [Array] the storage that each version of the assembly names
        def lambda_version_storages(versions)
          return [] unless versions.is_a?(Array)

          versions.grep(Hash).map { |version| version.fetch(:storage) { version['storage'] } }
        end

        # The function returns its result for the record in the database. `lambda_authorize` accepts the result only
        # while that record holds the file that the function got. The attacher can hold a file that the record in the
        # database does not hold. Examples are the file of a new record, and a file that the application assigned and
        # did not save. The method thus reads the record again. This read costs at least one query, unless a lookup
        # method of the application answers it from a cache of its own.
        #
        # A model can read the data of the attachment with a query of its own, for example from the row of an
        # association. The method thus also builds the attacher of the record inside the block of `lambda_uncached`.
        # @return [Boolean] true if the record in the database holds the cached file
        # @raise the error of the model if the record is not in the database
        def lambda_record_holds?(cached_file)
          attacher = lambda_uncached do
            found = self.class.__send__(:find_record, record.class, lambda_record_id, lambda_record_server)
            found.__send__(:"#{name}_attacher")
          end
          self.class.__send__(:holds_file?, attacher, [cached_file.storage_key.to_s, cached_file.id])
        end

        # In a request or a job of Rails, the query cache of Active Record can hold the row of an earlier read of the
        # record. The block needs the row that the database holds. For an Active Record model, `lambda_uncached` thus
        # turns off the query cache for the block.
        #
        # Each connection pool of Active Record has a query cache of its own. A model can read the data of the
        # attachment through another pool. An example is the row of an association to a model of a second database.
        # The method thus turns off the query cache of each pool, and not only the cache of the pool of the model.
        #
        # An application can have hundreds of pools, for example one for each shard. One block inside another for
        # each pool needs a stack that grows with the number of pools. The method thus uses a loop: it turns off each
        # cache that is on, and turns it on again after the block.
        #
        # For a record that is no Active Record model, `lambda_uncached` only runs the block.
        #
        # The method does not turn off a cache of the application or of Sequel. For example, a Sequel model can read
        # the data from an associated record of a model with the `caching` plugin. The block can then read that cache.
        def lambda_uncached
          return yield unless defined?(ActiveRecord::Base) && record.is_a?(ActiveRecord::Base)

          pools = record.class.connection_handler.connection_pool_list(:all).select(&:query_cache_enabled)
          begin
            pools.each(&:disable_query_cache!)
            yield
          ensure
            pools.each(&:enable_query_cache!)
          end
        end

        # With its default options, the `static_cache` plugin of Sequel makes a model refuse each save. Such a model
        # class has the method `static_cache_allow_modifications?`, which then returns false. `lambda_save` cannot
        # store the result of the function in a record of such a model.
        # @return [Boolean] true if the static cache of the model class of the record refuses each save
        def lambda_model_refuses_saves?
          model = record.class
          model.respond_to?(:static_cache_allow_modifications?) && !model.static_cache_allow_modifications?
        end

        def lambda_default_values
          { callbackURL:    Shrine.opts[:callback_url],
            copy_original:  true,
            storages:       buckets_to_use(%i[cache store]),
            target_storage: :store }
        end

        # @param [Array] buckets that will be sent to Lambda function for use
        def buckets_to_use(buckets)
          buckets.map do |b|
            { b.to_s => { name: Shrine.storages[b].bucket.name, prefix: Shrine.storages[b].prefix } }
          end.reduce(:merge!)
        end

        # A cached instance of an AWS Lambda client.
        def lambda_client
          @lambda_client ||= Shrine.lambda_client
        end

        # Checks if the specified Lambda function is available.
        # @param [Symbol] function name
        def function_available?(function)
          Shrine.opts[:lambda_function_list].map(&:function_name).include?(function.to_s)
        end

        def prepare_assembly(assembly, cached_file, context)
          assembly[:path] = store.generate_location(cached_file, metadata: cached_file.metadata, context: context)
          # The uploader can return the same `storages` hash for each file. The upload options of one file go into a
          # copy, so that the function does not get them with the next file. The copy of a storage hash has a
          # `Symbol` in place of each `String` key, so `:upload_options` replaces an `'upload_options'` of the uploader.
          storages = lambda_storages(assembly[:storages])
          assembly[:storages] = storages.transform_values { |storage| lambda_symbol_keys(storage) }
          lambda_check_storages(assembly, cached_file)
          assembly[:storages].each do |s|
            upload_options = get_upload_options(cached_file, context, s)
            s[1][:upload_options] = upload_options if upload_options
          end
          cached_file.metadata['key'] = AwsLambda.signing_key(shrine_class, assembly[:context])
          assembly[:attachment] = cached_file
        end

        def get_upload_options(cached_file, context, storage)
          options = store.opts[:upload_options][storage[0].to_sym]
          options = options.call(cached_file, context) if options.respond_to?(:call)
          options
        end
      end

      module ClassMethods
        # Creates a new AWS Lambda client
        #
        # `configure` also stores a known option with the value false. The client can raise `NoMethodError` for such a
        # credential or region. The client thus gets nil in its place, as for an option that is not set.
        # @param (see Aws::Lambda::Client#initialize)
        def lambda_client(access_key_id:     opts[:access_key_id],
                          secret_access_key: opts[:secret_access_key],
                          region:            opts[:region], **args)
          Aws::Lambda::Client.new(args.merge!(access_key_id:     access_key_id || nil,
                                              secret_access_key: secret_access_key || nil,
                                              region:            region || nil))
        end

        # Memoize and returns a list of your Lambda functions. For each function, the
        # response includes the function configuration information.
        #
        # @param (see Aws::Lambda::Client#list_functions)
        # @param force [Boolean] reloading the list via request to AWS if true
        def lambda_function_list(master_region: nil, function_version: 'ALL', marker: nil, items: 100, force: false)
          fl = opts[:lambda_function_list]
          return fl unless force || fl.nil? || fl.empty?

          opts[:lambda_function_list] = lambda_client.list_functions(master_region:    master_region,
                                                                     function_version: function_version,
                                                                     marker:           marker,
                                                                     max_items:        items).functions
        end
      end
    end

    register_plugin(:aws_lambda, AwsLambda)
  end
end
