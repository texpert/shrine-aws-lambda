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

      # If promoting was not yet overridden, it is set to automatically trigger
      # Lambda processing defined in `Shrine#lambda_process`.
      def self.configure(uploader, settings = {})
        SETTINGS.each do |key, value|
          # An empty `signing_secret` gives a signing key that a visitor can compute.
          missing = value == :required && settings[key].to_s.empty?
          raise Error, "The :#{key} option is required for Lambda plugin" if missing

          uploader.opts[key] = settings.delete(key) if settings[key]
        end

        uploader.opts[:backgrounding_promote] = proc { lambda_process }

        return unless logger

        settings.each_key do |key|
          logger.info "The :#{key} option is not supported by the Lambda plugin"
        end
      end

      def self.logger
        return @logger if defined?(@logger)

        @logger = if Shrine.respond_to?(:logger)
                    Shrine.logger
                  elsif uploader.respond_to?(:logger)
                    uploader.logger
                  end
      end

      # It loads the backgrounding plugin, so that it can override promoting.
      def self.load_dependencies(uploader, _opts = {})
        uploader.plugin :backgrounding
      end

      module AttacherClassMethods
        # Loads the attacher from the data, and triggers its instance AWS Lambda
        # processing method. Intended to be used in a background job.
        def lambda_process(attacher_class, record_class, record_id, name, file_data)
          attacher_class = Object.const_get(attacher_class)
          record         = find_record(Object.const_get(record_class), record_id)

          attacher = attacher_class.retrieve(model: record, name: name, file: file_data)
          attacher.lambda_process
          attacher
        end

        # Parses the payload of the Lambda request to the callback URL and loads the Shrine Attacher from the
        # received context.
        # Derives the signing key from the `signing_secret` option and from the file that the record holds, and uses
        # it for calculating the signature of the received from Lambda request. Then it compares the calculated and
        # received signatures.
        #
        # If the signatures are equal, it returns the attacher and the hash of the parsed result from Lambda, else -
        # it returns false. It also returns false if the record does not hold the file that the function got.
        # @param [Hash] headers from the Lambda request
        # @option headers [String] 'User-Agent' The AWS Lambda function user agent
        # @option headers [String] 'Content-Type' 'application/json'
        # @option headers [String] 'Host'
        # @option headers [String] 'X-Amz-Date' The date and time of the signature
        # @option headers [String] 'Authorization' The AWS authorization string
        # @param [String] body of the Lambda request
        # @return [Array] Shrine Attacher and the Lambda result (the request body parsed to a hash) if signature in
        #   received headers matches locally computed AWS signature
        # @return [false] if signature in received headers doesn't match locally computed AWS signature, or if the
        #   record holds no file, or if the body does not have the format of a Lambda result, or if its context names
        #   no model with this attachment
        # @raise the error of the model if the record does not exist, for example because the user deleted it
        def lambda_authorize(headers, body)
          result = parse_result(body)
          return false unless result

          context  = result['context']
          attacher = context_attacher(context)

          return false unless attacher && signature_matched?(attacher, headers, body, callback_url(context))

          [attacher, result]
        end

        private

        # @return [Hash, nil] the parsed body, or nil if the body does not have the format of a Lambda result
        def parse_result(body)
          result = JSON.parse(body.to_s)
          result if result.is_a?(Hash) && valid_context?(result['context'])
        rescue JSON::ParserError
          nil
        end

        def valid_context?(context)
          return false unless context.is_a?(Hash) && text?(context['name'])

          record = context['record']
          return false unless record.is_a?(Array) && record.size == 2 && text?(record.first)

          context['callback_url'].nil? || http_url?(context['callback_url'])
        end

        # `JSON.parse` keeps a byte sequence that is not valid UTF-8. Ruby raises an error when it makes the name of a
        # constant or of a method from such a string.
        def text?(value)
          value.is_a?(String) && value.valid_encoding?
        end

        def http_url?(url)
          uri = URI.parse(url.to_s)
          uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
        rescue URI::InvalidURIError
          false
        end

        # The request is not authorised yet, so the context can name any class and any id. Shrine gives the attacher
        # method also to each class that includes the attachment, and a model also has a finder. The plugin reads the
        # database only for a class that has both.
        # @return [Shrine::Attacher, nil] the attacher that the context names, or nil if no model has this attachment
        # @raise the error of the model if the record does not exist
        def context_attacher(context)
          class_name, id = context['record']
          attacher_name  = :"#{context['name']}_attacher"
          record_class   = Object.const_get(class_name) if constant?(class_name)
          return unless model?(record_class, attacher_name) && primary_key?(record_class, id)

          find_record(record_class, id).__send__(attacher_name)
        end

        # Ruby raises NameError for a string that is no constant name. It raises TypeError for a name such as
        # `RUBY_VERSION::Foo`, which goes through a constant that is no module.
        def constant?(name)
          Object.const_defined?(name)
        rescue NameError, TypeError
          false
        end

        # An id array is the key of one record only for a model with a composite primary key. For any other model, the
        # finder reads each record of the array.
        def primary_key?(record_class, id)
          key = record_class.primary_key if record_class.respond_to?(:primary_key)
          return false if id.is_a?(Hash) || id.is_a?(Array) != key.is_a?(Array)

          !id.is_a?(Array) || (id.size == key.size && id.none? { |part| part.is_a?(Array) || part.is_a?(Hash) })
        end

        # A Sequel model finds a record by its primary key with `with_pk!`: its `find` method takes a filter.
        def find_record(record_class, id)
          record_class.respond_to?(:with_pk!) ? record_class.with_pk!(id) : record_class.find(id)
        end

        # A model is a class that includes the attachment and has the finder that `find_record` calls. A constant can
        # also be an object that answers each message, such as `Sequel::VIRTUAL_ROW`. Such an object also answers
        # `is_a?`, so the test is `Class#===`, which does not call the object.
        def model?(record_class, attacher_name)
          return false unless Class === record_class # rubocop:disable Style/CaseEquality

          record_class.respond_to?(attacher_name) &&
            (record_class.respond_to?(:with_pk!) || record_class.respond_to?(:find))
        end

        # The function signs the URL that `lambda_process` sent. An uploader can override this URL, so the context holds
        # it. A function that `lambda_process` started before an upgrade of the gem has no URL in its context.
        def callback_url(context)
          context['callback_url'] || Shrine.opts[:callback_url]
        end

        def signature_matched?(attacher, headers, body, url)
          signing_key = attacher.__send__(:lambda_signing_key)
          return false unless signing_key

          incoming_auth_header = auth_header_hash(headers['Authorization'])
          credential = incoming_auth_header['Credential'].to_s.split('/')
          return false unless credential.size == 5 && credential.none?(&:empty?)

          signer = build_signer(credential, signing_key, headers['x-amz-security-token'])
          signature = signer.sign_request(http_method: 'PUT',
                                          url:         url,
                                          headers:     { 'X-Amz-Date' => headers['X-Amz-Date'] },
                                          body:        body)
          calculated_signature = auth_header_hash(signature.headers['authorization'])['Signature']

          # The time of this comparison does not depend on the number of equal bytes.
          OpenSSL.secure_compare(incoming_auth_header['Signature'].to_s, calculated_signature)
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
          header.to_s.split(/ |, |=/).drop(1).each_slice(2).select { |pair| pair.size == 2 }.to_h
        end
      end

      module AttacherMethods
        # Triggers AWS Lambda processing defined by the user in the uploader's `lambda_process_versions` method,
        # first checking if the specified Lambda function is available (raising an error if not).
        #
        # Derives a signing key from the `signing_secret` option, and passes the key to the Lambda function for
        # signing the request. The key goes into the metadata of the cached file in the payload only: the record does
        # not get it, and this method does not save the record.
        #
        # Stores the class name and the primary key of the DB record, the attachment name, the attacher class name and
        # the callback URL into the context attribute of the Lambda function invocation payload. Also stores the cached
        # file hash object and the generated path into the payload.
        #
        # After the AWS Lambda function invocation, a `Shrine::Error` will be raised if the response is containing
        # errors. No more response analysis is performed, because Lambda is invoked asynchronously (note the
        # `invocation_type`: 'Event' in the `invoke` call). The results will be sent by Lambda by HTTP requests to
        # the callback URL.
        def lambda_process
          cached_file = copy_of_cached_file
          assembly = lambda_default_values
          assembly.merge!(store.lambda_process_versions(cached_file, context))
          function = assembly.delete(:function)
          raise Error, 'No Lambda function specified!' unless function
          raise Error, "Function #{function} not available on Lambda!" unless function_available?(function)

          prepare_assembly(assembly, cached_file, context)
          assembly[:context] = { 'record'       => [record.class.name, record_id],
                                 'name'         => name,
                                 'shrine_class' => self.class.name,
                                 'callback_url' => assembly[:callbackURL] }

          response = lambda_client.invoke(function_name:   function,
                                          invocation_type: 'Event',
                                          payload:         assembly.to_json)
          raise Error, "#{response.function_error}: #{response.payload.read}" if response.function_error
        end

        # Receives the `result` hash after Lambda request was authorized. The result could contain an array of
        # processed file versions data hashes, or a single file data hash, if there were no versions and the original
        # attached file was just moved to the target storage bucket.
        #
        # Deletes the signing key, which the function copies into the original file's metadata. Converts the file data
        # to the format of the column (a JSON string, or a hash for a `json` or `jsonb` column), and writes it into the
        # `attribute` of the Shrine attacher's record.
        #
        # Saves the record without validation, through the `activerecord` or the `sequel` plugin of Shrine. After a
        # successful save, loads the attachment again, so that the attacher and the record return the stored file.
        # @param [Hash] result
        # @return [Object] a truthy value after a successful save, else false or nil. The method returns false if the
        #   attachment in the database changed after the attacher loaded it. The result then belongs to the old file, so
        #   the method does not store it.
        # @raise [Shrine::Error] if Shrine cannot load the file data of the result. The record then keeps its cached
        #   file.
        def lambda_save(result)
          data = lambda_file_data(result)
          check_file_data(data)
          column_value = serialize_column(data)
          saved = atomic_persist { record.__send__(:"#{attribute}=", column_value) }
          reload if saved
          saved
        rescue Shrine::AttachmentChanged
          false
        end

        private

        # The key that the Lambda function signs its request with. The record does not hold it. `lambda_process` and
        # `lambda_authorize` derive it from the `signing_secret` option, the record, the attachment name and the file.
        # A request is thus valid only while the record holds the file that the function got.
        # @return [String, nil] the signing key, or nil if the record holds no file or holds versions
        def lambda_signing_key
          return unless file.is_a?(Shrine::UploadedFile)

          message = [record.class.name, record_id, name, file.storage_key, file.id].to_json
          OpenSSL::HMAC.hexdigest('SHA256', lambda_signing_secret, message)
        end

        # An uploader class gets a copy of the options of `Shrine` when the application defines it. A class from before
        # the load of the plugin thus has no copy of the secret, and the method then reads the option of `Shrine`.
        def lambda_signing_secret
          shrine_class.opts[:signing_secret] || Shrine.opts[:signing_secret]
        end

        # The primary key of a Sequel model can have a name other than `id`.
        def record_id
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
        # @return [Hash] the versions data hashes, or the single file data hash, without the signing key
        def lambda_file_data(result)
          versions = result['versions']
          if versions
            # The function sends null for a version that it could not make.
            data = versions.compact.reduce(:merge!)
            original = data['original']
          else
            data = original = result['original'] || result.except('context')
          end
          original&.dig('metadata')&.delete('key')

          data
        end

        # Shrine must be able to load the data that the record gets. The error comes before the save, so the record
        # keeps its cached file.
        def check_file_data(data)
          file = uploaded_file(data)
          raise Error, 'The Lambda result has no file data!' if file.respond_to?(:empty?) && file.empty?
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
          assembly[:storages].each do |s|
            upload_options = get_upload_options(cached_file, context, s)
            s[1][:upload_options] = upload_options if upload_options
          end
          cached_file.metadata['key'] = lambda_signing_key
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
        # @param (see Aws::Lambda::Client#initialize)
        def lambda_client(access_key_id:     opts[:access_key_id],
                          secret_access_key: opts[:secret_access_key],
                          region:            opts[:region], **args)
          Aws::Lambda::Client.new(args.merge!(access_key_id:     access_key_id,
                                              secret_access_key: secret_access_key,
                                              region:            region))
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
