# frozen_string_literal: true

require 'active_record'
require 'active_support/core_ext/hash/indifferent_access'
require 'active_support/ordered_options'
require 'concurrent/map'
require 'delegate'
require 'shrine'
require 'shrine/plugins/activerecord'
require 'shrine/plugins/sequel'
require 'shrine/storage/s3'
require 'shrine/plugins/aws_lambda'

class LambdaUploader < Shrine
  plugin :versions

  def lambda_process_versions(io, context)
    assembly = { function: 'ImageResizeOnDemand' } # Here the AWS Lambda function name is specified

    # Check if the original file format is a image format supported by the Sharp.js library
    if %w[image/gif image/jpeg image/png image/tiff image/webp].include?(io&.data&.dig('metadata', 'mime_type'))
      case context[:name]
        when :avatar
          assembly[:versions] =
            [{ name: :size40, storage: :store, width: 40, height: 40, format: :jpg }]
      end
    end
    assembly
  end
end

RSpec.describe Shrine::Plugins::AwsLambda do
  let(:filename) { 'some_file.png' }
  let(:shrine) { Class.new(Shrine) }
  # The values of `SETTINGS` are no valid options: `lambda_process` refuses the callback URL `:required`.
  let(:settings) do
    Shrine::Plugins::AwsLambda::SETTINGS.merge(signing_secret: 'the secret of the application',
                                               callback_url:   'https://example.com/lambda')
  end
  let(:user) { user_class.new }
  let(:user_class) do
    user_class = stub_const('User', Class.new(ActiveRecord::Base))
    user_class.table_name = :users
    user_class
  end

  # The context that `lambda_process` sends for a record with a cached file.
  def lambda_context(class_name, id, file_id, **more)
    { record: [class_name, id], name: 'avatar', file: ['cache', file_id], callback_url: 'https://example.com/lambda',
      **more }
  end

  # The key that the plugin derives for the context of a request body or of a function payload.
  def signing_key(json = body)
    context = JSON.parse(json)['context']
    message = JSON.generate([*context['record'], context['name'], *context['file']])
    OpenSSL::HMAC.hexdigest('SHA256', 'the secret of the application', message)
  end

  # Signs the request as the Lambda function does, with the given secret, for the callback URL of the context.
  def signed_headers(body, secret, url: JSON.parse(body).dig('context', 'callback_url'), date: '20200307T210133Z',
                     token: nil)
    signer = Aws::Sigv4::Signer.new(service: 'handler', region: 'us-east-1', access_key_id: 'AKIAI2YBN2CKB6DH77ZQ',
                                    secret_access_key: secret, session_token: token, apply_checksum_header: false)
    signature = signer.sign_request(http_method: 'PUT', url: url, headers: { 'X-Amz-Date' => date }, body: body)
    headers = { 'X-Amz-Date' => date, 'Authorization' => signature.headers['authorization'] }

    token ? headers.merge('x-amz-security-token' => token) : headers
  end

  describe '#configure' do
    context 'when a known option is passed' do
      # The plugin deletes each known key from the hash that it gets, so it gets a copy.
      before { shrine.plugin :aws_lambda, settings.dup }

      it "sets the received options as uploader's options" do
        expect(shrine.opts).to include(settings)
      end
    end

    context 'when an option with an unknown key is passed' do
      let(:option) { { callback_url: 'some_url', signing_secret: 'a secret', unknown_key: 'some value' } }

      context 'when the plugin has a logger' do
        it 'logs the unsupported options' do
          output = StringIO.new
          allow(described_class).to receive(:logger).and_return(Logger.new(output))

          shrine.plugin :aws_lambda, option

          expect(output.string).to include('The :unknown_key option is not supported by the Lambda plugin')
        end
      end

      context 'when the plugin has no logger' do
        it 'sets the known options and raises no error' do
          allow(described_class).to receive(:logger).and_return(nil)

          expect { shrine.plugin :aws_lambda, option }.not_to raise_error
          expect(shrine.opts[:callback_url]).to eql('some_url')
        end
      end
    end

    context 'when a known option has the value false' do
      it 'sets the option and does not log it as an unsupported option' do
        output = StringIO.new
        allow(described_class).to receive(:logger).and_return(Logger.new(output))

        shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: 'a secret', validate_params: false

        expect(shrine.opts).to include(validate_params: false)
        expect(output.string).to be_empty
      end
    end

    context 'when a known option has the value nil' do
      it 'keeps the value of an earlier call and does not log the option as an unsupported option' do
        output = StringIO.new
        allow(described_class).to receive(:logger).and_return(Logger.new(output))

        shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: 'a secret', region: 'eu-west-1'
        shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: 'a secret', region: nil

        expect(shrine.opts).to include(region: 'eu-west-1')
        expect(output.string).to be_empty
      end
    end

    context 'when a required option is not passed' do
      let(:option) { { access_key_id: 'some value' } }

      it 'raise error' do
        expect { shrine.plugin :aws_lambda, option }
          .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                              'The :callback_url option is required for Lambda plugin')
      end
    end

    context 'when the signing secret is not passed' do
      it 'raises an error' do
        expect { shrine.plugin :aws_lambda, callback_url: 'some_url' }
          .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                              'The :signing_secret option is required for Lambda plugin')
      end
    end

    context 'when the signing secret is empty' do
      it 'raises an error' do
        expect { shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: '' }
          .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                              'The :signing_secret option is required for Lambda plugin')
      end
    end

    context 'when the signing secret is false' do
      it 'raises an error' do
        expect { shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: false }
          .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                              'The :signing_secret option is required for Lambda plugin')
      end
    end

    context 'when the signing secret is not a String' do
      # An unquoted number in the credentials of the application gives an `Integer`.
      [1_234_567_890, :secret, true].each do |secret|
        it "raises an error for #{secret.inspect}" do
          expect { shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: secret }
            .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                                'The :signing_secret option of the Lambda plugin must be a String')
        end
      end
    end

    context 'when the callback URL is empty' do
      it 'raises an error' do
        expect { shrine.plugin :aws_lambda, callback_url: '', signing_secret: 'a secret' }
          .to raise_exception(Shrine::Plugins::AwsLambda::Error,
                              'The :callback_url option is required for Lambda plugin')
      end
    end
  end

  describe '#load_dependencies' do
    context 'when the plugin is registered' do
      before { allow(shrine).to receive(:plugin).with(:aws_lambda, settings).and_call_original }

      after { shrine.plugin :aws_lambda, settings }

      it 'is loading its dependencies via load_dependencies class method' do
        expect(described_class).to receive(:load_dependencies).with(shrine, settings)
      end

      it "is registering its dependencies via Shrine's plugin method" do
        expect(shrine).to receive(:plugin).with(:aws_lambda, settings)
        expect(shrine).to receive(:plugin).with(:backgrounding)
      end
    end
  end

  describe '.signing_key' do
    let(:context) { { 'record' => ['User', 1], 'name' => 'avatar', 'file' => %w[cache a.png] } }

    it 'reads the secret of Shrine for an uploader class that has no copy of the secret' do
      Shrine.plugin :aws_lambda, settings.dup
      early_uploader = Class.new(Shrine)
      early_uploader.opts.delete(:signing_secret)

      expect(described_class.signing_key(early_uploader, context)).to eql(signing_key({ context: context }.to_json))
    end
  end

  describe '.lambda_client' do
    it 'gives the client nil in place of a credential or a region with the value false' do
      shrine.plugin :aws_lambda, callback_url: 'some_url', signing_secret: 'a secret', access_key_id: false,
                                 secret_access_key: false, region: false
      expect(Aws::Lambda::Client).to receive(:new).with({ access_key_id: nil, secret_access_key: nil, region: nil })

      shrine.lambda_client
    end
  end

  describe 'AttacherClassMethods' do
    before do
      configure_uploader_class(Shrine)
      user_class.include shrine.attachment(:avatar)
    end

    after { ActiveRecord::Base.remove_connection }

    describe '#lambda_process' do
      context 'when saving user with an attached avatar, the Attacher class method lambda_process is called' do
        it 'retrieves the attacher and calls lambda_process on the attacher instance' do
          user.avatar = FakeIO.new('file', filename: filename)
          file_data = user.avatar

          allow(Shrine::Attacher).to receive(:lambda_process).and_call_original
          allow(Shrine::Attacher).to receive(:retrieve).and_call_original

          expect(Shrine::Attacher)
            .to receive(:lambda_process).with(
              'Shrine::Attacher', 'User', 1, :avatar, { 'id' => file_data.id, 'storage' => file_data.storage_key.to_s }
            )
          expect(Shrine::Attacher).to receive(:retrieve)
          expect_any_instance_of(Shrine::Attacher).to receive(:lambda_process)

          user.save!
        end
      end

      context 'when saving user with no attached avatar' do
        it 'the Attacher class method lambda_process is not called' do
          allow(Shrine::Attacher).to receive(:lambda_process).and_call_original

          expect(Shrine::Attacher).not_to receive(:lambda_process)

          user.save!
        end
      end
    end

    describe '#lambda_authorize' do
      let(:headers) { JSON.parse(File.read("#{RSPEC_ROOT}/fixtures/event_headers.json")) }
      let(:body) { File.read("#{RSPEC_ROOT}/fixtures/event_body.txt") }
      let(:auth_header) do
        { 'Credential'    => 'AKIAI2YBN2CKB6DH77ZQ/20200307/us-east-1/handler/aws4_request',
          'SignedHeaders' => 'host;x-amz-date',
          'Signature'     => '693c6c6232b5494660d5aed1e7b6f2c8995d2ccc0cc0123545eccbbfc9bf8f9a' }
      end
      let(:signature) { instance_double(Aws::Sigv4::Signature) }

      let(:cached_data) do
        { 'id' => 'd46bd213658257d4913247d62d74760f.png', 'storage' => 'cache',
          'metadata' => { 'filename' => 'aurel.png' } }
      end

      before { user.save! }

      context 'when signature in received headers matches locally computed AWS signature' do
        it 'returns the attacher and the hash of the parsed result from Lambda' do
          user.update_column(:avatar_data, cached_data.to_json)

          allow(Shrine::Attacher).to receive(:auth_header_hash).and_call_original
          expect(Shrine::Attacher)
            .to receive(:auth_header_hash).with(headers['Authorization']).and_return(auth_header)

          allow(Shrine::Attacher).to receive(:build_signer).and_call_original
          expect(Shrine::Attacher).to receive(:build_signer)

          allow_any_instance_of(Aws::Sigv4::Signer).to receive(:sign_request).and_return(signature)
          expect_any_instance_of(Aws::Sigv4::Signer)
            .to receive(:sign_request).with(http_method: 'PUT',
                                            url:         'https://texpert.localtunnel.me/lambda',
                                            headers:     { 'X-Amz-Date' => headers['X-Amz-Date'] },
                                            body:        body)

          allow(signature).to receive(:headers).and_return('authorization' => headers['Authorization'])

          result = Shrine::Attacher.lambda_authorize(headers, body)

          expect(result).to be_a(Array)
          attacher_from_result = result[0]
          expect(attacher_from_result).to be_a(Shrine::Attacher)
          expect(attacher_from_result.record).to be_a(User)
          expect(attacher_from_result.name).to be(:avatar)
          expect(result[1]).to eql(JSON.parse(body))
        end
      end

      context 'when signature in received headers does not match locally computed AWS signature' do
        it 'returns false' do
          user.update_column(:avatar_data, cached_data.to_json)

          allow_any_instance_of(Aws::Sigv4::Signer).to receive(:sign_request).and_return(signature)

          allow(signature).to receive(:headers).and_return('authorization' => headers['Authorization'].chop)

          result = Shrine::Attacher.lambda_authorize(headers, body)

          expect(result).to be(false)
        end
      end

      context 'when the Authorization header is missing or malformed' do
        before { user.update_column(:avatar_data, cached_data.to_json) }

        [nil, '', 'Bearer token', 'AWS4-HMAC-SHA256 Credential=AKIAI2YBN2CKB6DH77ZQ, Signature=693c6c62',
         'AWS4-HMAC-SHA256 Credential=AKIAI2YBN2CKB6DH77ZQ//us-east-1/handler/aws4_request',
         'AWS4-HMAC-SHA256 Credential=/20200307/us-east-1/handler/aws4_request, Signature=693c6c62'].each do |header|
          it "returns false for #{header.inspect}, and builds no signer" do
            expect(Shrine::Attacher).not_to receive(:build_signer)

            expect(Shrine::Attacher.lambda_authorize({ 'Authorization' => header }, body)).to be(false)
          end
        end

        # Puma gives each header value as a binary `String`. Another caller can give a `String` with another encoding.
        it 'returns false for a header with the UTF-8 encoding and a byte that is not valid UTF-8' do
          header = "AWS4-HMAC-SHA256 Credential=AKIA/20200307/us-east-1/handler/aws4_request, Signature=\xFF"

          expect(Shrine::Attacher.lambda_authorize({ 'Authorization' => header }, body)).to be(false)
        end

        it 'returns false for a binary header with a byte outside ASCII and a date with a letter outside ASCII' do
          header = "AWS4-HMAC-SHA256 Credential=AKIA/20200307/us-\xFF/handler/aws4_request, Signature=00".b
          headers = { 'Authorization' => header, 'X-Amz-Date' => 'é' }

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end

        # The signer joins the token with the date. Two values with a byte outside ASCII and with different encodings
        # raise `Encoding::CompatibilityError` there, so the plugin gives the signer a binary copy of each.
        it 'returns false for a security token with a letter outside ASCII and a date with a byte outside ASCII' do
          headers = signed_headers(body, signing_key).merge('X-Amz-Date' => "\xFF".b, 'x-amz-security-token' => 'é')

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end

        it 'returns false for a header with a complete credential and no signature' do
          header = 'AWS4-HMAC-SHA256 Credential=AKIAI2YBN2CKB6DH77ZQ/20200307/us-east-1/handler/aws4_request'

          expect(Shrine::Attacher.lambda_authorize({ 'Authorization' => header }, body)).to be(false)
        end
      end

      # The signer writes the date into its `Authorization` header, where a space or an equals sign divides the parts.
      context 'when the X-Amz-Date header has a space or an equals sign' do
        let(:body) { { context: lambda_context('User', user.id, cached_data['id']), original: {} }.to_json }

        ['a b', '=', 'a=b'].each do |date|
          it "returns false for #{date.inspect}" do
            user.update_column(:avatar_data, cached_data.to_json)
            headers = signed_headers(body, signing_key).merge('X-Amz-Date' => date)

            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end
        end

        # The plugin reads the signature at the end of the header that the signer computes. A split of that header
        # at each space loses the signature of this request, which is correct for its date.
        it 'accepts a request with the correct signature for the date "a b"' do
          user.update_column(:avatar_data, cached_data.to_json)
          signature = signed_headers(body, signing_key, date: 'a b')['Authorization'][/\h+\z/]
          credential = 'AKIAI2YBN2CKB6DH77ZQ/20200307/us-east-1/handler/aws4_request'
          headers = { 'X-Amz-Date'    => 'a b',
                      'Authorization' => "AWS4-HMAC-SHA256 Credential=#{credential}, Signature=#{signature}" }

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be_a(Array)
        end
      end

      context 'when the body is not a JSON object with a context object' do
        ['', 'text', '[]', '{}', '{"context":[]}'].each do |malformed_body|
          it "returns false for #{malformed_body.inspect}" do
            expect(Shrine::Attacher.lambda_authorize(headers, malformed_body)).to be(false)
          end
        end
      end

      context 'when the request is signed with the key of its context' do
        before { user.update_column(:avatar_data, cached_data.to_json) }

        # Each request has one defect and the signature for its own callback URL, so only the check of that defect
        # refuses it.
        context 'when the context has one defect' do
          { 'a name that is not a String'       => { name: 1 },
            'no name'                           => { name: nil },
            'a record that is not a pair'       => { record: ['User'] },
            'a class name that is not a String' => { record: [1, 1] },
            'a server that is not a String'     => { server: 1 },
            'a callback URL that is not HTTP'   => { callback_url: 'ftp://example.com/lambda' },
            'a callback URL with no host'       => { callback_url: 'http:/lambda' },
            'a callback URL of 2,049 bytes'     => { callback_url: "https://example.com/#{'a' * 2029}" } }
            .each do |defect, change|
            it "returns false for #{defect}" do
              body = { context: lambda_context('User', user.id, cached_data['id'], **change), original: {} }.to_json

              expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)).to be(false)
            end
          end
        end

        # The record of these requests does not exist. Without the test of the file, `lambda_authorize` looks for
        # the record and raises the error of the model.
        context 'when the file of the context has a wrong format' do
          { 'a file that is not a pair' => ['cache'], 'a file id that is not a String' => ['cache', 1] }
            .each do |defect, file|
            it "returns false for #{defect}" do
              body = { context: lambda_context('User', 0, cached_data['id'], file: file), original: {} }.to_json

              expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)).to be(false)
            end
          end
        end

        context 'when the callback URL of the context has 2,048 bytes' do
          it 'returns the attacher and the result' do
            context = lambda_context('User', user.id, cached_data['id'],
                                     callback_url: "https://example.com/#{'a' * 2028}")
            body = { context: context, original: {} }.to_json

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)).to be_a(Array)
          end
        end

        # The signer of the spec cannot sign for these values either, so each request has the signature for another
        # URL.
        context 'when the signer cannot sign for the callback URL of the context' do
          [nil, 'not a URL', 'mailto:a@example.com', 'mailto:x', 'https://example.com/lambda?&a=1'].each do |url|
            it "returns false for the callback URL #{url.inspect}" do
              context = lambda_context('User', user.id, cached_data['id'], callback_url: url)
              body = { context: context, original: {} }.to_json
              headers = signed_headers(body, signing_key(body), url: 'https://example.com/lambda')

              expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
            end
          end
        end

        # Only the test of the encoding of the body refuses this request: its context is valid.
        context 'when the result has a byte that is not valid UTF-8' do
          it 'returns false' do
            body = { context: lambda_context('User', user.id, cached_data['id']), original: { id: 'FILE' } }.to_json
            binary_body = body.b.sub('FILE'.b, "\xFF".b)
            headers = signed_headers(binary_body, signing_key(binary_body))

            expect(Shrine::Attacher.lambda_authorize(headers, binary_body)).to be(false)
          end
        end
      end

      context 'when a value of the context is not valid UTF-8' do
        let(:body) { { context: lambda_context('User', 1, 'a.png'), original: {} }.to_json }

        { 'the class name'      => ['"User"', "\"\xFF\""],
          'the attachment name' => ['"avatar"', "\"av\xFF\""],
          'the file id'         => ['"a.png"', "\"\xFF.png\""] }.each do |value, (valid, invalid)|
          it "returns false when #{value} has the byte FF" do
            binary_body = body.b.sub(valid.b, invalid.b)

            expect(Shrine::Attacher.lambda_authorize(headers, binary_body)).to be(false)
          end
        end
      end

      # `JSON.parse` accepts one half of a surrogate pair, and `JSON.generate` refuses the `String` that it gives.
      context 'when a value of the context is one half of a surrogate pair' do
        let(:body) { { context: lambda_context('User', 1, 'a.png'), original: {} }.to_json }

        { 'the class name'      => ['"User"', '"\udc00"'],
          'the record id'       => ['["User",1]', '["User","\udc00"]'],
          'the attachment name' => ['"avatar"', '"\udc00"'],
          'the file id'         => ['"a.png"', '"\udc00"'] }.each do |value, (valid, invalid)|
          it "returns false for #{value}" do
            expect(Shrine::Attacher.lambda_authorize(headers, body.sub(valid) { invalid })).to be(false)
          end
        end
      end

      # `JSON.parse` gives `Infinity` for this number, and `JSON.generate` refuses it.
      context 'when the record id is a number that is too large for a Float' do
        let(:body) { { context: lambda_context('User', 1, 'a.png'), original: {} }.to_json }

        it 'returns false' do
          expect(Shrine::Attacher.lambda_authorize(headers, body.sub('["User",1]') { '["User",1e400]' })).to be(false)
        end
      end

      context 'when a request with a wrong signature names no record with this attachment' do
        [['Nope', 1], ['nope', 1], ['String', 1], ['ActiveRecord::Base', 1], ['RUBY_VERSION::Foo', 1], ['User::', 1],
         ['Sequel::VIRTUAL_ROW', 1], ['User', [1]], ['User', { id: 1 }]].each do |class_name, id|
          it "returns false for the record #{[class_name, id].inspect}" do
            user.update_column(:avatar_data, cached_data.to_json)
            body = { context: lambda_context(class_name, id, cached_data['id']) }.to_json

            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end
        end

        it 'returns false for an attachment that the record does not have' do
          user.update_column(:avatar_data, cached_data.to_json)
          body = { context: lambda_context('User', user.id, cached_data['id'], name: 'logo') }.to_json

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end

        it 'returns false for a class that includes the attachment and has no finder' do
          stub_const('Entity', Struct.new(:avatar_data)).include shrine.attachment(:avatar)
          body = { context: lambda_context('Entity', 1, cached_data['id']) }.to_json

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end

        it 'does not load the constant that the context names' do
          stub_const('Loads', Module.new).autoload(:Broken, 'a_file_that_does_not_exist')
          body = { context: lambda_context('Loads::Broken', 1, cached_data['id']) }.to_json

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end
      end

      context 'when the record does not exist' do
        let(:body) { { context: lambda_context('User', 0, cached_data['id']), original: {} }.to_json }

        it 'returns false for a request with a wrong signature, and does not read the record' do
          expect(User).not_to receive(:find)

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end

        it 'raises the error of the model for a request with a correct signature' do
          expect { Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body) }
            .to raise_error(ActiveRecord::RecordNotFound)
        end
      end

      context 'when the class name of the model has a letter outside ASCII' do
        let(:user_class) do
          user_class = stub_const('Élève', Class.new(ActiveRecord::Base))
          user_class.table_name = :users
          user_class
        end
        let(:body) { { context: lambda_context('Élève', user.id, cached_data['id']), original: {} }.to_json }

        it 'accepts a request that is signed with the key of the record' do
          user.update_column(:avatar_data, cached_data.to_json)
          headers = signed_headers(body, signing_key)

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be_a(Array)
        end
      end

      context 'when the uploader overrides the callback URL' do
        let(:body) do
          { context:  lambda_context('User', user.id, cached_data['id'], callback_url: 'https://example.com/other'),
            original: {} }.to_json
        end

        before { user.update_column(:avatar_data, cached_data.to_json) }

        it 'accepts a request that is signed for the URL of the context' do
          headers = signed_headers(body, signing_key, url: 'https://example.com/other')

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be_a(Array)
        end

        it 'returns false for a request that is signed for the URL of the plugin' do
          headers = signed_headers(body, signing_key, url: Shrine.opts[:callback_url])

          expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
        end
      end

      context 'when the request has a well-formed AWS signature' do
        context 'when the secret is the key that the plugin derives for the attachment' do
          before { user.update_column(:avatar_data, cached_data.to_json) }

          it 'returns the attacher and the hash of the parsed result from Lambda' do
            attacher, result = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body)

            expect(attacher.record).to eql(user)
            expect(result).to eql(JSON.parse(body))
          end

          it 'derives the key from the signing secret, the record, the attachment name and the file' do
            message = ['User', user.id, 'avatar', 'cache', cached_data['id']].to_json
            key = OpenSSL::HMAC.hexdigest('SHA256', 'the secret of the application', message)

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, key), body)).to be_a(Array)
          end

          # A function can sign the session token of its credentials, in the header `x-amz-security-token`.
          it 'accepts a request that signs the session token of the function' do
            headers = signed_headers(body, signing_key, token: 'a session token')

            expect(headers['Authorization']).to include('SignedHeaders=host;x-amz-date;x-amz-security-token')
            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be_a(Array)
          end

          # `to_json` of Active Support writes the `&` of this file id as an escape, and `JSON.generate` does not.
          it 'derives the key from the JSON text that JSON.generate writes' do
            user.update_column(:avatar_data, cached_data.merge('id' => 'R&D.png').to_json)
            body = { context: lambda_context('User', user.id, 'R&D.png'), original: {} }.to_json
            message = %(["User",#{user.id},"avatar","cache","R&D.png"])
            key = OpenSSL::HMAC.hexdigest('SHA256', 'the secret of the application', message)

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, key), body)).to be_a(Array)
          end
        end

        context 'when the secret is a key from the metadata of the file' do
          it 'returns false' do
            cached_data['metadata']['key'] = 'big_secret'
            user.update_column(:avatar_data, cached_data.to_json)

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, 'big_secret'), body)).to be(false)
          end
        end

        context 'when the secret is the key of another record' do
          it 'returns false' do
            user.update_column(:avatar_data, cached_data.to_json)
            other_user = User.create!
            other_user.update_column(:avatar_data, cached_data.to_json)
            other_key = signing_key({ context: lambda_context('User', other_user.id, cached_data['id']) }.to_json)

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, other_key), body)).to be(false)
          end
        end

        context 'when the record no longer has an attachment' do
          it 'returns false' do
            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body)).to be(false)
          end
        end

        context 'when the record holds a file with the same id in another storage' do
          it 'returns false' do
            user.update_column(:avatar_data, cached_data.merge('storage' => 'store').to_json)

            expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body)).to be(false)
          end
        end

        context 'when the record holds another file than the function got' do
          it 'returns false' do
            user.update_column(:avatar_data, cached_data.to_json)
            headers = signed_headers(body, signing_key)
            user.update_column(:avatar_data, cached_data.merge('id' => 'new.png').to_json)

            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end
        end

        context 'when the result of the request is already saved' do
          let(:body) do
            { context:  lambda_context('User', user.id, cached_data['id']),
              original: { id: 'stored.png', storage: 'store', metadata: {} } }.to_json
          end

          it 'returns false for the same request' do
            user.update_column(:avatar_data, cached_data.to_json)
            headers = signed_headers(body, signing_key)
            attacher, result = Shrine::Attacher.lambda_authorize(headers, body)
            attacher.lambda_save(result)

            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end
        end

        context 'when the secret is the string "key"' do
          let(:headers) { signed_headers(body, 'key') }

          it 'returns false for a record that has no attachment' do
            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end

          it 'returns false for a record that has an attachment' do
            user.update_column(:avatar_data, cached_data.to_json)

            expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
          end
        end
      end
    end
  end

  describe 'a record with a json column' do
    let(:original) { { 'id' => 'original.png', 'storage' => 'store', 'metadata' => { 'key' => 'big_secret' } } }
    let(:body) { { context: lambda_context('User', user.id, 'cached.png'), original: original }.to_json }
    let(:shrine) do
      stub_const('JsonUploader', Class.new(Shrine) do
        def lambda_process_versions(_io, _context) = { function: 'Resize' }
      end)
    end

    before do
      configure_uploader_class(Shrine)
      user_class.table_name = :json_users
      user_class.include shrine.attachment(:avatar)
      user.save!
      user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} })
    end

    after { ActiveRecord::Base.remove_connection }

    it 'authorises the callback request and stores the result as a hash' do
      attacher, result = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body)
      attacher.lambda_save(result)

      saved_user = User.find(user.id)
      expect(saved_user.avatar_data).to eql('id' => 'original.png', 'storage' => 'store', 'metadata' => {})
      expect(saved_user.avatar.id).to eql('original.png')
    end

    it 'sends the derived key to the function and keeps the hash of the column' do
      client = Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } })
      allow_any_instance_of(JsonUploader::Attacher).to receive_messages(function_available?: true,
                                                                        get_upload_options:  nil,
                                                                        lambda_client:       client)

      attacher = Shrine::Attacher.lambda_process('JsonUploader::Attacher', 'User', user.id, :avatar,
                                                 { 'id' => 'cached.png', 'storage' => 'cache' })

      payload = JSON.parse(client.api_requests.last[:params][:payload])
      expect(payload.dig('context', 'file')).to eql(%w[cache cached.png])
      expect(payload.dig('attachment', 'metadata', 'key')).to eql(signing_key(payload.to_json))
      expect(attacher.file.metadata).not_to have_key('key')
      expect(User.find(user.id).avatar_data).to eql('id' => 'cached.png', 'storage' => 'cache', 'metadata' => {})
    end

    it 'refuses a callback request with a different signing key' do
      expect(Shrine::Attacher.lambda_authorize(signed_headers(body, 'other'), body)).to be(false)
    end

    it 'raises an error for a version that is a JSON String, and keeps the cached file in the record' do
      attacher = User.find(user.id).avatar_attacher
      version = { 'id' => 'size40.png', 'storage' => 'store', 'metadata' => {} }.to_json

      expect { attacher.lambda_save('versions' => [version]) }.to raise_error(Shrine::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    # The uploader has no `derivatives` plugin, so its attacher does not load the derivatives of the result.
    it 'stores only the id, the storage and the metadata of a file' do
      attacher = User.find(user.id).avatar_attacher
      derivatives = { 'size40' => { 'id' => 'size40.png', 'storage' => 'store', 'metadata' => {} } }
      attacher.lambda_save('original' => original.merge('etag' => 'abc', 'derivatives' => derivatives))

      expect(User.find(user.id).avatar_data).to eql('id' => 'original.png', 'storage' => 'store', 'metadata' => {})
    end

    it 'stores a file whose id is a number, which the record loads again' do
      attacher = User.find(user.id).avatar_attacher
      attacher.lambda_save('original' => original.merge('id' => 5))

      expect(User.find(user.id).avatar.id).to be(5)
    end

    # `JSON.parse` gives `Infinity` for the id 1e400. Without the test of the plugin, Shrine loads the file, and the
    # column stores null as its id.
    it 'raises an error for a file id that JSON cannot hold, and keeps the cached file in the record' do
      attacher = User.find(user.id).avatar_attacher
      result = JSON.parse('{"original":{"id":1e400,"storage":"store","metadata":{}}}')

      expect { attacher.lambda_save(result) }.to raise_error(Shrine::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    # The column gets the data as a hash. Without the test of the plugin, Active Record writes the JSON text at the
    # save, and `JSON::GeneratorError` comes from there.
    it 'raises an error for a value that JSON cannot hold, and keeps the cached file in the record' do
      attacher = User.find(user.id).avatar_attacher
      result = JSON.parse('{"original":{"id":"o.png","storage":"store","metadata":{"filename":"\udc00"}}}')

      expect { attacher.lambda_save(result) }.to raise_error(Shrine::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    it 'raises an error for a result that Shrine cannot load, and keeps the cached file in the record' do
      attacher = User.find(user.id).avatar_attacher

      expect { attacher.lambda_save('versions' => [{ 'original' => original }]) }.to raise_error(Shrine::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end
  end

  describe 'an uploader with the derivatives plugin and the versions_compatibility option' do
    let(:shrine) do
      stub_const('DerivativesUploader', Class.new(Shrine) { plugin :derivatives, versions_compatibility: true })
    end
    let(:original) { { 'id' => 'original.png', 'storage' => 'store', 'metadata' => {} } }
    let(:size40) { { 'id' => 'size40.png', 'storage' => 'store', 'metadata' => {} } }
    let(:attacher) { User.find(user.id).avatar_attacher }

    before do
      configure_uploader_class(Shrine)
      user_class.include shrine.attachment(:avatar)
      user.save!
      user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} }.to_json)
    end

    after { ActiveRecord::Base.remove_connection }

    it 'stores a result with versions, which the attacher loads as the file and its derivatives' do
      expect(attacher.lambda_save('versions' => [{ 'size40' => size40 }, { 'original' => original }])).to be(true)

      saved_attacher = User.find(user.id).avatar_attacher
      expect(saved_attacher.file.id).to eql('original.png')
      expect(saved_attacher.derivatives.keys).to eql([:size40])
    end

    it 'stores a result with versions in the derivatives format, with the original version as the file' do
      attacher.lambda_save('versions' => [{ 'size40' => size40 }, { 'original' => original }])

      saved_data = JSON.parse(User.find(user.id).avatar_data)
      expect(saved_data).to eql(original.merge('derivatives' => { 'size40' => size40 }))
    end

    it 'removes the signing key from a derivative that is a JSON String, and stores the derivative as a hash' do
      derivative = size40.merge('metadata' => { 'key' => 'big_secret' }).to_json
      attacher.lambda_save('original' => original.merge('derivatives' => { 'size40' => derivative }))

      saved_data = JSON.parse(User.find(user.id).avatar_data)
      expect(saved_data).to eql(original.merge('derivatives' => { 'size40' => size40 }))
    end

    it 'removes the signing key from the metadata of each derivative' do
      derivative = size40.merge('metadata' => { 'key' => 'big_secret' })
      attacher.lambda_save('original' => original.merge('derivatives' => { 'size40' => derivative }))

      expect(User.find(user.id).avatar_data).not_to include('big_secret')
      expect(User.find(user.id).avatar_attacher.derivatives.keys).to eql([:size40])
    end

    # Shrine raises `JSON::ParserError` for the first version, and `ArgumentError` for the second.
    ['x', 1].each do |version|
      it "raises the error of the plugin for the version #{version.inspect}, which Shrine cannot load" do
        expect { attacher.lambda_save('versions' => [{ 'size40' => version }, { 'original' => original }]) }
          .to raise_error(Shrine::Plugins::AwsLambda::Error)
        expect(User.find(user.id).avatar.id).to eql('cached.png')
      end
    end

    # The attacher loads this hash as one derivative, and then cannot give its data.
    it 'raises the error of the plugin for derivatives that are one file' do
      result = { 'original' => original.merge('derivatives' => size40) }

      expect { attacher.lambda_save(result) }.to raise_error(Shrine::Plugins::AwsLambda::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    # The record gets the data in the derivatives format. There the attacher reads a derivative, and a file with no
    # derivatives, only when its id is a `String`. Without the test of the plugin, `lambda_save` stores these two
    # results, and the record cannot load them again.
    it 'raises the error of the plugin for an original file with no other version, whose id is not a String' do
      result = { 'versions' => [nil, { 'original' => original.merge('id' => 5) }] }

      expect { attacher.lambda_save(result) }.to raise_error(Shrine::Plugins::AwsLambda::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    it 'raises the error of the plugin for a derivative that is a JSON String, whose id is not a String' do
      result = { 'original' => original.merge('derivatives' => { 'size40' => size40.merge('id' => 5).to_json }) }

      expect { attacher.lambda_save(result) }.to raise_error(Shrine::Plugins::AwsLambda::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end

    it 'stores a result with versions and no original file, which the attacher loads as derivatives' do
      expect(attacher.lambda_save('versions' => [{ 'size40' => size40 }])).to be(true)

      expect(User.find(user.id).avatar_attacher.derivatives.keys).to eql([:size40])
    end

    it 'raises an error for a result with no file data, and keeps the cached file in the record' do
      expect { attacher.lambda_save('context' => {}) }.to raise_error(Shrine::Error)
      expect(User.find(user.id).avatar.id).to eql('cached.png')
    end
  end

  describe 'an attacher class whose initializer needs an option of the attachment' do
    let(:shrine) do
      stub_const('FolderUploader', Class.new(Shrine)).tap do |uploader|
        uploader::Attacher.class_eval do
          def initialize(folder:, **)
            @folder = folder
            super(**)
          end
        end
      end
    end

    before do
      configure_uploader_class(Shrine)
      user_class.include shrine::Attachment(:avatar, folder: 'docs')
      user.save!
      user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} }.to_json)
    end

    after { ActiveRecord::Base.remove_connection }

    it 'stores the result' do
      attacher = User.find(user.id).avatar_attacher
      original = { 'id' => 'original.png', 'storage' => 'store', 'metadata' => {} }

      expect(attacher.lambda_save('original' => original)).to be(true)
      expect(User.find(user.id).avatar.id).to eql('original.png')
    end
  end

  # An application can define methods with these two names in its attacher class. The plugin names its own methods
  # `lambda_uploaded_files` and `lambda_record_id`, so the methods of the application do not replace them.
  describe 'an attacher class with methods of its own that have the names uploaded_files and record_id' do
    let(:shrine) do
      stub_const('NamesUploader', Class.new(Shrine) do
        def lambda_process_versions(_io, _context) = { function: 'Resize' }
      end).tap do |uploader|
        uploader::Attacher.class_eval do
          def uploaded_files(_object = nil) = [file]
          def record_id = 0
        end
      end
    end

    before do
      configure_uploader_class(Shrine)
      user_class.include shrine::Attachment(:avatar)
      user.save!
      user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} }.to_json)
    end

    after { ActiveRecord::Base.remove_connection }

    it 'removes the signing key from the file that lambda_save stores' do
      attacher = User.find(user.id).avatar_attacher
      original = { 'id' => 'original.png', 'storage' => 'store', 'metadata' => { 'key' => 'big_secret' } }

      expect(attacher.lambda_save('original' => original)).to be(true)
      expect(User.find(user.id).avatar_data).not_to include('big_secret')
    end

    it 'sends the primary key of the record to the function' do
      client = Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } })
      allow_any_instance_of(NamesUploader::Attacher).to receive_messages(function_available?: true,
                                                                         get_upload_options:  nil,
                                                                         lambda_client:       client)

      Shrine::Attacher.lambda_process('NamesUploader::Attacher', 'User', user.id, :avatar,
                                      { 'id' => 'cached.png', 'storage' => 'cache' })

      payload = JSON.parse(client.api_requests.last[:params][:payload])
      expect(payload.dig('context', 'record')).to eql(['User', user.id])
    end
  end

  # Each other example that reaches the instance method `lambda_process` stubs `function_available?` and
  # `get_upload_options`. These examples stub only the Lambda client.
  describe 'the function list of the application, and an uploader with the upload_options plugin' do
    let(:client) { Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } }) }
    let(:shrine) do
      stub_const('OptionsUploader', Class.new(Shrine) do
        plugin :upload_options, cache: { acl: 'private' },
                                store: ->(io, context) { { acl: 'public-read', tagging: "#{context[:name]}=#{io.id}" } }

        def lambda_process_versions(_io, _context) = { function: 'ImageResizeOnDemand' }
      end)
    end

    before do
      configure_uploader_class(Shrine)
      user_class.include shrine::Attachment(:avatar)
      user.save!
      user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} }.to_json)
      allow_any_instance_of(OptionsUploader::Attacher).to receive(:lambda_client).and_return(client)
    end

    after { ActiveRecord::Base.remove_connection }

    def lambda_process
      Shrine::Attacher.lambda_process('OptionsUploader::Attacher', 'User', user.id, :avatar,
                                      { 'id' => 'cached.png', 'storage' => 'cache' })
    end

    it 'starts a function that the function list holds' do
      lambda_process

      expect(client.api_requests.last[:params][:function_name]).to eql('ImageResizeOnDemand')
    end

    it 'raises an error and starts no function for a function that the function list does not hold' do
      Shrine.opts[:lambda_function_list] = lambda_functions('Other')

      expect { lambda_process }
        .to raise_error(Shrine::Plugins::AwsLambda::Error, 'Function ImageResizeOnDemand not available on Lambda!')
      expect(client.api_requests).to be_empty
    end

    it 'sends the upload options of each storage, and calls an option block with the cached file and the context' do
      lambda_process

      storages = JSON.parse(client.api_requests.last[:params][:payload])['storages']
      expect(storages.dig('cache', 'upload_options')).to eql('acl' => 'private')
      expect(storages.dig('store', 'upload_options')).to eql('acl' => 'public-read', 'tagging' => 'avatar=cached.png')
    end
  end

  describe 'a Sequel record in an application without Active Record' do
    let(:original) { { 'id' => 'original.png', 'storage' => 'store', 'metadata' => { 'key' => 'big_secret' } } }
    let(:body) { { context: lambda_context('SequelUser', user.id, 'cached.png'), original: original }.to_json }
    let(:uploader) do
      stub_const('SequelUploader', Class.new(Shrine) do
        plugin :sequel

        def lambda_process_versions(_io, _context) = { function: 'Resize' }
      end)
    end
    let(:database) { Sequel.sqlite }
    let(:cached_data) { { id: 'cached.png', storage: 'cache', metadata: {} } }
    let(:user_class) do
      database.create_table(:users) do
        primary_key :id
        String :avatar_data, text: true
      end
      stub_const('SequelUser', Class.new(Sequel::Model(database[:users])))
    end
    let(:user) { user_class[2] }

    before do
      configure_uploader_class(Shrine)
      user_class.include uploader::Attachment(:avatar)
      user_class.create
      user_class.create(avatar_data: cached_data.to_json)
      ActiveRecord::Base.remove_connection
      hide_const('ActiveRecord')
    end

    after { database.disconnect }

    it 'authorises the callback request and stores the result in the record of the request' do
      attacher, result = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key), body)

      expect(attacher.lambda_save(result)).to be_truthy
      expect(user_class[2].avatar.data).to eql('id' => 'original.png', 'storage' => 'store', 'metadata' => {})
      expect(user_class[1].avatar).to be_nil
    end

    it 'passes the record of the job and the derived key to the function, and keeps the key out of the record' do
      client = Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } })
      allow_any_instance_of(SequelUploader::Attacher).to receive_messages(function_available?: true,
                                                                          get_upload_options:  nil,
                                                                          lambda_client:       client)

      Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                      { 'id' => 'cached.png', 'storage' => 'cache' })

      payload = JSON.parse(client.api_requests.last[:params][:payload])
      expect(payload.dig('context', 'record')).to eql(['SequelUser', 2])
      expect(payload.dig('attachment', 'metadata', 'key')).to eql(signing_key(payload.to_json))
      expect(user_class[2].avatar.metadata).not_to have_key('key')
    end
  end

  describe 'a Sequel record with a composite primary key' do
    let(:uploader) { stub_const('SequelUploader', Class.new(Shrine) { plugin :sequel }) }
    let(:database) { Sequel.sqlite }
    let(:user_class) do
      database.create_table(:users) do
        Integer :tenant
        Integer :number
        String :avatar_data, text: true
        primary_key %i[tenant number]
      end
      stub_const('SequelUser', Class.new(Sequel::Model(database[:users])))
    end

    before do
      configure_uploader_class(Shrine)
      user_class.include uploader::Attachment(:avatar)
      database[:users].insert(tenant: 1, number: 2, avatar_data: '{"id":"cached.png","storage":"cache","metadata":{}}')
    end

    after do
      database.disconnect
      ActiveRecord::Base.remove_connection
    end

    it 'authorises a callback request whose id array is the primary key of the record' do
      body = { context: lambda_context('SequelUser', [1, 2], 'cached.png'), original: {} }.to_json
      attacher, = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)

      expect(attacher.record.pk).to eql([1, 2])
    end

    [[1], [[1, 2]], [1, 2, 3], 1].each do |id|
      it "returns false for the id #{id.inspect}" do
        body = { context: lambda_context('SequelUser', id, 'cached.png'), original: {} }.to_json
        key = signing_key({ context: lambda_context('SequelUser', [1, 2], 'cached.png') }.to_json)
        headers = signed_headers(body, key)

        expect(Shrine::Attacher.lambda_authorize(headers, body)).to be(false)
      end
    end
  end

  describe 'the background job and the callback request of a Sequel record' do
    let(:cached_data) { { 'id' => 'cached.png', 'storage' => 'cache', 'metadata' => { 'filename' => 'aurel.png' } } }
    let(:client) { Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } }) }
    let(:payload) { JSON.parse(client.api_requests.last[:params][:payload]) }
    let(:uploader) do
      stub_const('SequelUploader', Class.new(Shrine) do
        plugin :sequel

        def lambda_process_versions(_io, _context) = { function: 'Resize' }
      end)
    end

    before do
      configure_uploader_class(Shrine)
      user_class.include uploader::Attachment(:avatar)
      allow_any_instance_of(SequelUploader::Attacher).to receive_messages(function_available?: true,
                                                                          get_upload_options:  nil,
                                                                          lambda_client:       client)
    end

    after { ActiveRecord::Base.remove_connection }

    context 'when the data column has the type jsonb' do
      # The mock runs no SQL. It records each statement and returns the row of the `fetch` option.
      let(:database) do
        Sequel.mock(host: 'postgres', numrows: 1).tap do |database|
          database.extension(:pg_json)
          database.columns = %i[id avatar_data]
          database.fetch = { id: 2, avatar_data: Sequel.pg_jsonb(cached_data) }
        end
      end
      let(:user_class) do
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) do
          def self.db_schema = { id: { type: :integer }, avatar_data: { type: :jsonb } }
        end)
      end

      it 'sends a key to the function and does not write the record' do
        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(payload.dig('attachment', 'metadata', 'key')).to be_a(String)
        expect(database.sqls.grep(/\AUPDATE/)).to be_empty
      end
    end

    # Shrine starts the transaction of `atomic_persist` on the default server. The mock records each statement, and
    # it adds the name of the server to a statement that does not run on the default server.
    context 'when the record is on another server of the database' do
      let(:database) do
        Sequel.mock(host: 'postgres', servers: { s1: {} }, columns: %i[id avatar_data], numrows: 1,
                    fetch: { id: 2, avatar_data: cached_data.to_json })
      end

      def result
        { 'context'  => { 'file' => %w[cache cached.png] },
          'original' => { 'id' => 'stored.png', 'storage' => 'store', 'metadata' => {} } }
      end

      def one_transaction_on_the_server
        ['BEGIN -- s1', a_string_matching(/\ASELECT .+ FOR UPDATE -- s1\z/),
         a_string_matching(/\AUPDATE .+stored\.png.+ -- s1\z/), 'COMMIT -- s1']
      end

      shared_examples 'a record of the server s1' do
        it 'locks the row and saves the record in one transaction on that server' do
          attacher = record.avatar_attacher
          database.sqls

          expect(attacher.lambda_save(result)).to be_truthy
          expect(database.sqls).to match(one_transaction_on_the_server)
        end

        it 'reads the record on that server before the invocation, and names the server in the context' do
          attacher = record.avatar_attacher
          database.sqls
          attacher.lambda_process

          expect(database.sqls).to contain_exactly(a_string_matching(/\ASELECT .+ -- s1\z/))
          expect(payload.dig('context', 'server')).to eql('s1')
        end

        it 'reads the record of a callback request on the server that its context names' do
          body = { context: lambda_context('SequelUser', 2, 'cached.png', server: 's1'), original: {} }.to_json
          database.sqls
          attacher, = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)

          expect(database.sqls).to contain_exactly(a_string_matching(/\ASELECT .+ -- s1\z/))
          expect(attacher.record.this.opts[:server]).to be(:s1)
        end
      end

      context 'when the dataset of the model names the server' do
        let(:user_class) { stub_const('SequelUser', Class.new(Sequel::Model(database[:users].server(:s1)))) }

        def record = user_class.first

        it_behaves_like 'a record of the server s1'
      end

      context 'when the record comes from a shard of the sharding plugin of Sequel' do
        let(:user_class) { stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) { plugin :sharding }) }

        def record = user_class.server(:s1).first

        it_behaves_like 'a record of the server s1'

        it 'reads the record of the job on the server that the job names' do
          database.sqls
          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' }, server: :s1)

          expect(database.sqls).to all(end_with('-- s1'))
          expect(payload.dig('context', 'server')).to eql('s1')
        end
      end
    end

    # Sequel sends a read to the `:read_only` server, for example a replica that holds an older row. The mock adds the
    # name of the server to a statement that does not run on the default server.
    context 'when the database has a read-only server' do
      let(:database) do
        Sequel.mock(host: 'postgres', servers: { read_only: {}, s1: {} }, columns: %i[id avatar_data], numrows: 1,
                    fetch: { id: 2, avatar_data: cached_data.to_json })
      end
      let(:user_class) { stub_const('SequelUser', Class.new(Sequel::Model(database[:users]))) }

      it 'reads the record on the default server before the invocation' do
        attacher = user_class.first.avatar_attacher
        database.sqls
        attacher.lambda_process

        expect(database.sqls).to contain_exactly(a_string_matching(/\ASELECT .+ LIMIT 1\z/))
        expect(payload['context']).not_to have_key('server')
      end

      it 'reads the record of a callback request on the default server' do
        body = { context: lambda_context('SequelUser', 2, 'cached.png'), original: {} }.to_json
        database.sqls

        expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)).to be_a(Array)
        expect(database.sqls).to contain_exactly(a_string_matching(/\ASELECT .+ LIMIT 1\z/))
      end

      it 'reads the record on the server that the dataset of the model names' do
        user_class.dataset = database[:users].server(:s1)
        database.sqls
        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(database.sqls).to all(end_with('-- s1'))
        expect(client.api_requests.size).to be(1)
      end

      it 'reads the record of a model with the caching plugin on the default server' do
        cache = Class.new do
          def get(_key) = nil
          def set(_key, _record, _ttl) = nil
        end.new
        user_class.plugin(:caching, cache)
        attacher = user_class.first.avatar_attacher
        database.sqls
        attacher.lambda_process

        expect(database.sqls).to contain_exactly(a_string_matching(/\ASELECT .+ LIMIT 1\z/))
      end
    end

    # In some of these examples, the cache holds an older record. A write through the dataset runs no hook of the
    # model, so the cache keeps the record.
    context 'when the model has the caching plugin of Sequel' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          String :avatar_data, text: true
        end
        cache = Class.new do
          def initialize = @records = {}
          def get(key) = @records[key]
          def set(key, record, _ttl) = @records[key] = record
          def delete(key) = @records.delete(key)
        end.new
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) { plugin :caching, cache })
      end

      after { database.disconnect }

      it 'raises an error and starts no function for a file that the database no longer holds' do
        database[:users].insert(id: 2, avatar_data: cached_data.to_json)
        attacher = user_class[2].avatar_attacher
        database[:users].update(avatar_data: cached_data.merge('id' => 'other.png').to_json)

        expect { attacher.lambda_process }
          .to raise_error(Shrine::Plugins::AwsLambda::Error, /does not hold this file/)
        expect(client.api_requests).to be_empty
      end

      it 'authorises a callback request for the file that the database holds' do
        database[:users].insert(id: 2, avatar_data: cached_data.merge('id' => 'other.png').to_json)
        user_class[2]
        database[:users].update(avatar_data: cached_data.to_json)
        body = { context: lambda_context('SequelUser', 2, 'cached.png'), original: {} }.to_json

        expect(Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)).to be_a(Array)
      end

      it 'leaves the record of the cache as it is' do
        database[:users].insert(id: 2, avatar_data: cached_data.to_json)
        cached = user_class[2]
        body = { context: lambda_context('SequelUser', 2, 'cached.png'), original: {} }.to_json

        Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)

        expect(user_class.cache_get_pk(2)).to be(cached)
      end

      it 'keeps a result that a hook of the model refuses out of the record of the cache' do
        user_class.define_method(:before_save) { cancel_action('refused') }
        database[:users].insert(id: 2, avatar_data: cached_data.to_json)
        user_class[2]
        stored = { 'id' => 'stored.png', 'storage' => 'store', 'metadata' => {} }
        body = { context: lambda_context('SequelUser', 2, 'cached.png'), original: stored }.to_json
        attacher, result = Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body)

        expect { attacher.lambda_save(result) }.to raise_error(Sequel::HookFailed)
        expect(JSON.parse(user_class[2].avatar_data)).to include('id' => 'cached.png')
      end

      it 'starts the function for a model that defines its own reader for the key column' do
        user_class.define_method(:[]) { |column| column == :id ? "U-#{super(column)}" : super(column) }
        database[:users].insert(id: 2, avatar_data: cached_data.merge('id' => 'other.png').to_json)
        user_class[2]
        database[:users].update(avatar_data: cached_data.to_json)

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end

      context 'when the application defines a values method for each model of Sequel' do
        before { Sequel::Model.define_method(:values) { super().except(:id) } }

        after { Sequel::Model.remove_method(:values) }

        it 'starts the function for the file that the database holds' do
          database[:users].insert(id: 2, avatar_data: cached_data.merge('id' => 'other.png').to_json)
          user_class[2]
          database[:users].update(avatar_data: cached_data.to_json)

          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' })

          expect(client.api_requests.size).to be(1)
        end
      end
    end

    # The lookup of a model with an async dataset returns a proxy of its result. Ruby reads a proxy of nil as true.
    context 'when the model has an async dataset' do
      let(:database) { Sequel.sqlite.extension(:async_thread_pool) }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          String :avatar_data, text: true
        end
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users].async)))
      end

      after { database.disconnect }

      it 'raises the error of the model and starts no function for a record that is not there' do
        expect do
          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' })
        end.to raise_error(Sequel::NoMatchingRow)
        expect(client.api_requests).to be_empty
      end

      it 'raises the error of the model for a correctly signed request whose record is not there' do
        body = { context: lambda_context('SequelUser', 2, 'cached.png'), original: {} }.to_json

        expect { Shrine::Attacher.lambda_authorize(signed_headers(body, signing_key(body)), body) }
          .to raise_error(Sequel::NoMatchingRow)
      end
    end

    context 'when the model has an async dataset and the caching plugin of Sequel' do
      let(:database) { Sequel.sqlite.extension(:async_thread_pool) }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          String :avatar_data, text: true
        end
        cache = Class.new do
          def initialize = @records = {}
          def get(key) = @records[key]
          def set(key, record, _ttl) = @records[key] = record
          def delete(key) = @records.delete(key)
        end.new
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users].async)) { plugin :caching, cache })
      end

      after { database.disconnect }

      it 'starts the function' do
        database[:users].insert(id: 2, avatar_data: cached_data.to_json)

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end

      it 'raises the error of the model and starts no function for a record that is not there' do
        expect do
          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' })
        end.to raise_error(Sequel::NoMatchingRow)
        expect(client.api_requests).to be_empty
      end
    end

    # The `caching` plugin joins the parts of a composite key with a comma, so the keys of these two records give one
    # cache key.
    context 'when the cache of the caching plugin of Sequel holds another record under the same cache key' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          String :tenant
          String :number
          String :avatar_data, text: true
          primary_key %i[tenant number]
        end
        cache = Class.new do
          def initialize = @records = {}
          def get(key) = @records[key]
          def set(key, record, _ttl) = @records[key] = record
          def delete(key) = @records.delete(key)
        end.new
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) { plugin :caching, cache })
      end

      after { database.disconnect }

      it 'starts the function for the record that the job names' do
        database[:users].insert(tenant: 'x,y', number: 'z', avatar_data: cached_data.merge('id' => 'other.png').to_json)
        database[:users].insert(tenant: 'x', number: 'y,z', avatar_data: cached_data.to_json)
        user_class[['x,y', 'z']]

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', ['x', 'y,z'], :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(payload.dig('context', 'record')).to eql(['SequelUser', ['x', 'y,z']])
      end
    end

    # With its default options, the `static_cache` plugin makes the model refuse each save.
    context 'when the static_cache plugin of Sequel refuses each save of the model' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          String :avatar_data, text: true
        end
        database[:users].insert(id: 2, avatar_data: cached_data.to_json)
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) { plugin :static_cache })
      end

      after { database.disconnect }

      it 'raises an error and starts no function' do
        expect do
          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' })
        end.to raise_error(Shrine::Plugins::AwsLambda::Error, /refuses each save/)
        expect(client.api_requests).to be_empty
      end
    end

    # The `static_cache` plugin loads each record of the table once, and a later write does not change its cache.
    # With the option `frozen: false`, the model can save a record.
    context 'when the model has the static_cache plugin of Sequel' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          String :avatar_data, text: true
        end
        database[:users].insert(id: 2, avatar_data: cached_data.merge('id' => 'other.png').to_json)
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) { plugin :static_cache, frozen: false })
      end

      after { database.disconnect }

      it 'starts the function for the file that the database holds' do
        database[:users].update(avatar_data: cached_data.to_json)

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end

      it 'starts the function for a row that the static cache does not hold' do
        database[:users].insert(id: 3, avatar_data: cached_data.to_json)

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 3, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(payload.dig('context', 'record')).to eql(['SequelUser', 3])
      end
    end

    # The lookup of the parent class returns the record of the subclass, which can have another table name or another
    # primary key.
    context 'when the cache of Sequel holds the record of a subclass' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          primary_key :id
          Integer :number
          String :kind
          String :avatar_data, text: true
        end
        database.create_view(:admins, database[:users].where(kind: 'SequelAdmin'))
        cache = Class.new do
          def initialize = @records = {}
          def get(key) = @records[key]
          def set(key, record, _ttl) = @records[key] = record
          def delete(key) = @records.delete(key)
        end.new
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])) do
          plugin :caching, cache
          plugin :single_table_inheritance, :kind
        end)
      end

      after { database.disconnect }

      it 'starts the function for a subclass with its own dataset, when the job names the parent class' do
        admin_class = stub_const('SequelAdmin', Class.new(user_class))
        admin_class.set_dataset(database[:admins])
        admin_class.set_primary_key(:id)
        database[:users].insert(id: 2, kind: 'SequelAdmin', avatar_data: cached_data.to_json)
        user_class[2]

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end

      it 'starts the function for a subclass with its own primary key, when the job names the parent class' do
        admin_class = stub_const('SequelAdmin', Class.new(user_class))
        admin_class.set_dataset(database[:users].where(kind: 'SequelAdmin'))
        admin_class.set_primary_key(:number)
        database[:users].insert(id: 1, number: 7, avatar_data: cached_data.merge('id' => 'other.png').to_json)
        database[:users].insert(id: 2, number: 7, kind: 'SequelAdmin', avatar_data: cached_data.to_json)
        user_class[2]

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end

      it 'starts the function for a subclass with its own primary key when the model defines a values method' do
        user_class.define_method(:values) { [] }
        admin_class = stub_const('SequelAdmin', Class.new(user_class))
        admin_class.set_dataset(database[:users].where(kind: 'SequelAdmin'))
        admin_class.set_primary_key(:number)
        database[:users].insert(id: 2, number: 7, kind: 'SequelAdmin', avatar_data: cached_data.to_json)
        user_class[2]

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 2, :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(client.api_requests.size).to be(1)
      end
    end

    # Two jobs read the record four times. `with_pk!` of a Sequel dataset raises an error for a time key from the
    # third read.
    context 'when the primary key is a time' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          Time :created_at, primary_key: true
          String :avatar_data, text: true
        end
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])))
      end

      after { database.disconnect }

      it 'starts the function for each job of the record' do
        time = Time.utc(2026, 1, 2, 3, 4, 5)
        database[:users].insert(created_at: time, avatar_data: cached_data.to_json)

        2.times do
          Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', time, :avatar,
                                          { 'id' => 'cached.png', 'storage' => 'cache' })
        end

        expect(client.api_requests.size).to be(2)
      end
    end

    context 'when the primary key has a name other than id' do
      let(:database) { Sequel.sqlite }
      let(:user_class) do
        database.create_table(:users) do
          String :uuid, primary_key: true
          String :avatar_data, text: true
        end
        stub_const('SequelUser', Class.new(Sequel::Model(database[:users])))
      end

      after { database.disconnect }

      it 'passes the primary key of the record to the function' do
        database[:users].insert(uuid: 'a-uuid', avatar_data: cached_data.to_json)

        Shrine::Attacher.lambda_process('SequelUploader::Attacher', 'SequelUser', 'a-uuid', :avatar,
                                        { 'id' => 'cached.png', 'storage' => 'cache' })

        expect(payload.dig('context', 'record')).to eql(%w[SequelUser a-uuid])
      end
    end
  end

  describe 'Attacher instance methods' do
    before do
      configure_uploader_class(LambdaUploader)
      user_class.include Class.new(LambdaUploader).attachment(:avatar)
    end

    after { ActiveRecord::Base.remove_connection }

    describe '#lambda_process' do
      it 'invokes the lambda function, and the record keeps the cached file with its metadata' do
        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

        allow_any_instance_of(Shrine::Plugins::AwsLambda::AttacherMethods)
          .to receive(:function_available?).and_return(true)

        expect(LambdaUploader::Attacher).to receive(:retrieve).and_call_original

        expect_any_instance_of(LambdaUploader).to receive(:lambda_process_versions).and_call_original
        allow_any_instance_of(Shrine::Plugins::AwsLambda::AttacherMethods).to receive(:get_upload_options)
        expect_any_instance_of(Shrine).to receive(:generate_location).and_call_original
        expect_any_instance_of(Shrine).to receive(:basic_location)

        aws_lambda_client = Aws::Lambda::Client.new(stub_responses: true)
        allow_any_instance_of(Shrine::Plugins::AwsLambda::AttacherMethods)
          .to receive(:lambda_client).and_return(aws_lambda_client)

        aws_lambda_client.stub_responses(:invoke, { status_code: 200, headers: { 'header-name' => 'header-value' },
                                                    body: { function_error: '' }.to_json })

        user.save!
        user.reload.avatar_data

        expect(aws_lambda_client.api_requests.size).to be(1)
        expect(user.avatar.storage_key).to be(:cache)
        expect(user.avatar.metadata['filename']).to eql(filename)
        expect(user.avatar.metadata['mime_type']).to eql('image/png')
      end
    end

    describe '#lambda_process, at the invocation of the function' do
      let(:aws_lambda_client) { Aws::Lambda::Client.new(stub_responses: true) }

      before do
        allow_any_instance_of(LambdaUploader::Attacher).to receive_messages(function_available?: true,
                                                                            get_upload_options:  nil,
                                                                            lambda_client:       aws_lambda_client)
      end

      it 'sends the derived key to the function and keeps it out of the record' do
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('attachment', 'metadata', 'key')).to eql(signing_key(payload.to_json))
        expect(JSON.parse(User.find(user.id).avatar_data)['metadata']).not_to have_key('key')
        expect(user.avatar.metadata).not_to have_key('key')
      end

      it 'sends the upload options in a copy of the storages hash that the uploader returns' do
        storages = { 'cache' => { name: 'cache', prefix: nil }, 'store' => { name: 'store', prefix: nil } }
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
        allow_any_instance_of(LambdaUploader::Attacher).to receive(:get_upload_options).and_return(acl: 'public-read')
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('storages', 'store', 'upload_options')).to eql('acl' => 'public-read')
        expect(storages['store']).to eql(name: 'store', prefix: nil)
      end

      # The function reads the storage of the cached file in `storages`. Without that storage the function fails, and
      # the job gets no error.
      [nil, [], {}, { 'store' => { name: 'other-store' } }].each do |storages|
        it "raises an error and starts no function when the uploader gives #{storages.inspect} as the storages" do
          allow_any_instance_of(LambdaUploader)
            .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

          expect { user.save! }.to raise_error(Shrine::Plugins::AwsLambda::Error, /do not hold the storage :cache/)
          expect(aws_lambda_client.api_requests).to be_empty
        end
      end

      # The function copies the original file to the target storage only when `copy_original` is true.
      it 'raises an error and starts no function when the storages do not hold the target storage' do
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize',
                                                           storages: { cache: { name: 'other-cache' } })
        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

        expect { user.save! }.to raise_error(Shrine::Plugins::AwsLambda::Error, /do not hold the storage :store/)
        expect(aws_lambda_client.api_requests).to be_empty
      end

      # The function stores each version in the storage that the version names.
      [{ name: :size40, storage: :other_store }, { 'name' => 'size40', 'storage' => 'other_store' }].each do |version|
        it "raises an error and starts no function when the storages do not hold the storage of #{version.inspect}" do
          allow_any_instance_of(LambdaUploader)
            .to receive(:lambda_process_versions).and_return(function: 'Resize', versions: [version])
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

          expect { user.save! }
            .to raise_error(Shrine::Plugins::AwsLambda::Error, /do not hold the storage :?"?other_store/)
          expect(aws_lambda_client.api_requests).to be_empty
        end
      end

      it 'raises an error and starts no function when the target storage is nil' do
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', target_storage: nil)
        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

        expect { user.save! }.to raise_error(Shrine::Plugins::AwsLambda::Error, /do not hold the storage nil/)
        expect(aws_lambda_client.api_requests).to be_empty
      end

      # The function copies the original file only for a `copy_original` of true, and not for the `String` 'true'.
      [false, 'true'].each do |copy_original|
        it "starts the function without the target storage when copy_original is #{copy_original.inspect}" do
          allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions)
            .and_return(function: 'Resize', copy_original: copy_original, storages: { cache: { name: 'other-cache' } })
          aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!

          expect(aws_lambda_client.api_requests.size).to be(1)
        end
      end

      # A function of the application can read the versions in a form of its own.
      [%w[small large], 'thumbnails'].each do |versions|
        it "sends the versions #{versions.inspect}, which name no storage" do
          allow_any_instance_of(LambdaUploader)
            .to receive(:lambda_process_versions).and_return(function: 'Resize', versions: versions)
          aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!

          payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
          expect(payload['versions']).to eql(versions)
        end
      end

      # `to_json` of Active Support writes a `Time` in another form than `JSON.generate` does.
      # No record of the database has the stubbed id, so the example also stubs the read of that record.
      it 'derives the key from the form of the record id that the function gets' do
        allow_any_instance_of(LambdaUploader::Attacher)
          .to receive_messages(lambda_record_id: Time.utc(2026, 1, 2), lambda_record_holds?: true)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('attachment', 'metadata', 'key')).to eql(signing_key(payload.to_json))
      end

      it 'passes the callback URL that the uploader sets, also in the context' do
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', callbackURL: 'https://example.com/other')
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload['callbackURL']).to eql('https://example.com/other')
        expect(payload.dig('context', 'callback_url')).to eql('https://example.com/other')
      end

      # `lambda_authorize` refuses each request for such a URL, so the application would lose the result.
      { 'nil'                                            => nil,
        'a text that is no URL'                          => 'not a URL',
        'a URL that is no HTTP URL'                      => 'mailto:a@example.com',
        'a URL of more than 2,048 bytes'                 => "https://example.com/#{'a' * 2029}",
        'a URL with a query that the signer cannot sort' => 'https://example.com/lambda?a=1&&b=2' }.each do |name, url|
        it "raises an error and starts no function when the callback URL is #{name}" do
          allow_any_instance_of(LambdaUploader)
            .to receive(:lambda_process_versions).and_return(function: 'Resize', callbackURL: url)
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

          expect { user.save! }.to raise_error(Shrine::Plugins::AwsLambda::Error, /callback URL/)
          expect(aws_lambda_client.api_requests).to be_empty
        end
      end

      it 'starts the function for a callback URL of 2,048 bytes' do
        url = "https://example.com/#{'a' * 2028}"
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', callbackURL: url)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        expect(aws_lambda_client.api_requests.size).to be(1)
      end

      it 'reads a String key of the uploader hash as the Symbol key of the same name' do
        allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions)
          .and_return(function: 'Resize', 'callbackURL' => 'https://example.com/other', 'copy_original' => false)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        text = aws_lambda_client.api_requests.last[:params][:payload]
        payload = JSON.parse(text)
        expect(payload.dig('context', 'callback_url')).to eql('https://example.com/other')
        expect(payload).to include('callbackURL' => 'https://example.com/other', 'copy_original' => false)
        expect(%w[callbackURL copy_original].map { |key| text.scan("\"#{key}\":").size }).to eql([1, 1])
      end

      it 'starts the function that the uploader names with a String key' do
        allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions).and_return('function' => 'Resize')
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        expect(aws_lambda_client.api_requests.last[:params][:function_name]).to eql('Resize')
      end

      it 'reads the keys of a hash with indifferent access that the uploader returns' do
        assembly = ActiveSupport::HashWithIndifferentAccess.new(function: 'Resize', callbackURL: 'https://example.com/a')
        allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions).and_return(assembly)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        request = aws_lambda_client.api_requests.last[:params]
        expect(request[:function_name]).to eql('Resize')
        expect(request[:payload].scan('"callbackURL":').size).to be(1)
      end

      it 'reads the keys of a Hash subclass whose transform_keys returns String keys' do
        # `to_hash` and `to_h` of this class return the hash itself, and not a plain `Hash`.
        string_keys = Class.new(Hash) do
          def transform_keys(...) = self.class[super.transform_keys(&:to_s)]
          def to_h = self
        end
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(string_keys[function: 'Resize'])
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        expect(aws_lambda_client.api_requests.last[:params][:function_name]).to eql('Resize')
      end

      it 'writes the upload options into the storages that the uploader returns with a String key' do
        storages = { 'cache' => { name: 'other-cache', prefix: nil }, 'store' => { name: 'other-store', prefix: nil } }
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', 'storages' => storages)
        allow_any_instance_of(LambdaUploader::Attacher).to receive(:get_upload_options).and_return(acl: 'public-read')
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        text = aws_lambda_client.api_requests.last[:params][:payload]
        expect(JSON.parse(text).dig('storages', 'store')).to eql('name' => 'other-store', 'prefix' => nil,
                                                                 'upload_options' => { 'acl' => 'public-read' })
        expect(text.scan('"storages":').size).to be(1)
      end

      it 'replaces the upload options that the uploader gives with a String key in a storage hash' do
        store = { 'name' => 'other-store', 'upload_options' => { 'acl' => 'private' } }
        allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions)
          .and_return(function: 'Resize', storages: { 'cache' => { 'name' => 'other-cache' }, 'store' => store })
        allow_any_instance_of(LambdaUploader::Attacher).to receive(:get_upload_options).and_return(acl: 'public-read')
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        text = aws_lambda_client.api_requests.last[:params][:payload]
        expect(JSON.parse(text).dig('storages', 'store'))
          .to eql('name' => 'other-store', 'upload_options' => { 'acl' => 'public-read' })
        expect(text.scan('"upload_options":').size).to be(2)
        expect(store).to eql('name' => 'other-store', 'upload_options' => { 'acl' => 'private' })
      end

      it 'sends the inherited entries of a storage hash that is an InheritableOptions' do
        store = ActiveSupport::InheritableOptions.new(name: 'other-store', prefix: nil)
        allow_any_instance_of(LambdaUploader).to receive(:lambda_process_versions)
          .and_return(function: 'Resize', storages: { 'cache' => { name: 'other-cache' }, 'store' => store })
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('storages', 'store')).to include('name' => 'other-store')
      end

      it 'sends the inherited storages of a storages hash that is an InheritableOptions' do
        storages = ActiveSupport::InheritableOptions.new(cache: { name: 'other-cache' }, store: { name: 'other-store' })
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload['storages']).to eql('cache' => { 'name' => 'other-cache' },
                                           'store' => { 'name' => 'other-store' })
      end

      # The `transform_values` of the delegator reads only the entries that the options object holds itself.
      it 'sends the inherited storages of a delegator around an InheritableOptions' do
        options = ActiveSupport::InheritableOptions.new(cache: { name: 'other-cache' }, store: { name: 'other-store' })
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: SimpleDelegator.new(options))
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload['storages']).to eql('cache' => { 'name' => 'other-cache' },
                                           'store' => { 'name' => 'other-store' })
      end

      # The plugin reads a value with no `to_hash` method through `each_pair`, and an Array through `to_h`. The `each`
      # of a Struct gives only its values.
      { 'a Struct'                    => ->(hash) { Struct.new(*hash.keys).new(*hash.values) },
        'a delegator around a Struct' => ->(hash) { SimpleDelegator.new(Struct.new(*hash.keys).new(*hash.values)) },
        'a Concurrent::Map'           => ->(hash) { Concurrent::Map.new.tap { |map| hash.each { |k, v| map[k] = v } } },
        'an Array of pairs'           => lambda(&:to_a) }.each do |name, build|
        it "sends the storages of #{name}" do
          storages = build.call(cache: { name: 'other-cache' }, store: { name: 'other-store' })
          allow_any_instance_of(LambdaUploader)
            .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
          aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!

          payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
          expect(payload['storages']).to eql('cache' => { 'name' => 'other-cache' },
                                             'store' => { 'name' => 'other-store' })
        end
      end

      it 'sends one storage for a name that the storages hash gives as a String and as a Symbol' do
        storages = ActiveSupport::InheritableOptions.new('cache' => { name: 'other-cache' },
                                                         'store' => { name: 'parent-store' })
        storages.store = { name: 'own-store' }
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        text = aws_lambda_client.api_requests.last[:params][:payload]
        expect(text.scan('"store":').size).to be(1)
        expect(JSON.parse(text).dig('storages', 'store')).to eql('name' => 'own-store')
      end

      it 'raises an error and starts no function when the uploader gives an Array of names as the storages' do
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: %i[cache other_store])
        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

        expect { user.save! }.to raise_error(TypeError)
        expect(aws_lambda_client.api_requests).to be_empty
      end

      it 'sends the storages of an object with a transform_values method, and does not call its to_hash method' do
        storages = Class.new do
          def to_hash = raise('The plugin must not call this method.')

          def transform_values(&)
            { cache: { name: 'other-cache' }, store: { name: 'other-store' } }.transform_values(&)
          end
        end.new
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('storages', 'store')).to eql('name' => 'other-store')
      end

      it 'sends the storages of an object that is no Hash and has a to_hash method' do
        storages = Class.new do
          def to_hash = { cache: { name: 'other-cache' }, store: { name: 'other-store' } }
        end.new
        allow_any_instance_of(LambdaUploader)
          .to receive(:lambda_process_versions).and_return(function: 'Resize', storages: storages)
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })

        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        payload = JSON.parse(aws_lambda_client.api_requests.last[:params][:payload])
        expect(payload.dig('storages', 'store')).to eql('name' => 'other-store')
      end

      it 'starts the function when the record in the database holds the file of the attacher' do
        aws_lambda_client.stub_responses(:invoke, { status_code: 202 })
        user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
        user.save!

        expect { user.avatar_attacher.lambda_process }.to change { aws_lambda_client.api_requests.size }.from(1).to(2)
      end

      context 'when the record in the database does not hold the file of the attacher' do
        before { aws_lambda_client.stub_responses(:invoke, { status_code: 202 }) }

        it 'raises an error and starts no function for an assignment that is not saved' do
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!
          user.avatar = FakeIO.new('other file', filename: filename, content_type: 'image/png')

          expect { user.avatar_attacher.lambda_process }
            .to raise_error(Shrine::Plugins::AwsLambda::Error, /does not hold this file/)
          expect(aws_lambda_client.api_requests.size).to be(1)
        end

        it 'raises the error of the model and starts no function for a new record' do
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')

          expect { user.avatar_attacher.lambda_process }.to raise_error(ActiveRecord::RecordNotFound)
          expect(aws_lambda_client.api_requests).to be_empty
        end

        # The write through the raw connection does not clear the query cache of Active Record, like a write of
        # another process.
        it 'raises an error and starts no function when the query cache holds an older row of the record' do
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!
          other = { id: 'other.png', storage: 'cache', metadata: {} }.to_json

          ActiveRecord::Base.cache do
            attacher = User.find(user.id).avatar_attacher
            ActiveRecord::Base.connection.raw_connection.execute("UPDATE users SET avatar_data = '#{other}'")

            expect { attacher.lambda_process }
              .to raise_error(Shrine::Plugins::AwsLambda::Error, /does not hold this file/)
          end
          expect(aws_lambda_client.api_requests.size).to be(1)
        end

        # The model reads the data of the attachment with a query of its own. A model that keeps this data in the
        # row of an association does the same.
        it 'raises an error when the query cache holds older data of the attachment' do
          user.avatar = FakeIO.new('file', filename: filename, content_type: 'image/png')
          user.save!
          user_class.define_method(:avatar_data) { self.class.where(id: id).pick(:avatar_data) }
          other = { id: 'other.png', storage: 'cache', metadata: {} }.to_json

          ActiveRecord::Base.cache do
            attacher = User.find(user.id).avatar_attacher
            ActiveRecord::Base.connection.raw_connection.execute("UPDATE users SET avatar_data = '#{other}'")

            expect { attacher.lambda_process }
              .to raise_error(Shrine::Plugins::AwsLambda::Error, /does not hold this file/)
          end
          expect(aws_lambda_client.api_requests.size).to be(1)
        end
      end
    end

    describe '#lambda_save' do
      let(:context) { { 'record' => ['User', 1], 'name' => 'avatar', 'shrine_class' => 'LambdaUploader::Attacher' } }
      let(:metadata) { { 'size' => 64_684, 'filename' => 'aurel.png', 'mime_type' => 'image/png' } }
      let(:original) do
        { 'storage' => 'store', 'id' => 'user/1/avatar/d46bd213658257d4913247d62d74760f.png',
          'metadata' => metadata.merge('key' => 'big_secret') }
      end
      let(:saved_avatar) { User.find(user.id).avatar }

      before { user.save! }

      context 'when the result has no versions' do
        it 'stores the data of the original file, without the signing key' do
          user.avatar_attacher.lambda_save('context' => context, 'original' => original)

          expect(saved_avatar).to be_a(Shrine::UploadedFile)
          expect(saved_avatar.id).to eql(original['id'])
          expect(saved_avatar.storage_key).to be(:store)
          expect(saved_avatar.metadata).to eql(metadata)
        end
      end

      it 'loads the stored file into the attacher and the record' do
        user.avatar_attacher.lambda_save('context' => context, 'original' => original)

        expect(user.avatar_attacher.file.id).to eql(original['id'])
        expect(user.avatar.metadata).to eql(metadata)
      end

      context 'when a callback of the model stops the save' do
        it 'returns false and keeps the cached file in the attacher' do
          user.update_column(:avatar_data, original.merge('storage' => 'cache').to_json)
          user_class.before_save { throw :abort }
          attacher = User.find(user.id).avatar_attacher

          expect(attacher.lambda_save('context' => context, 'original' => original)).to be(false)
          expect(attacher.file.storage_key).to be(:cache)
        end
      end

      context 'when the user replaces the attachment before the save' do
        it 'returns false and keeps the new attachment' do
          user.update_column(:avatar_data, original.merge('storage' => 'cache').to_json)
          attacher = User.find(user.id).avatar_attacher
          user.update_column(:avatar_data, { id: 'new.png', storage: 'cache', metadata: {} }.to_json)

          expect(attacher.lambda_save('context' => context, 'original' => original)).to be(false)
          expect(saved_avatar.id).to eql('new.png')
        end
      end

      # A reload or a lock of the record also reloads its attacher, which then holds the file of the database.
      context 'when the endpoint reloads or locks the record before the save' do
        let(:context) { super().merge('file' => ['cache', original['id']]) }
        let(:attacher) { User.find(user.id).avatar_attacher }

        before { user.update_column(:avatar_data, original.merge('storage' => 'cache').to_json) }

        it 'returns false and keeps a new attachment of the user' do
          attacher
          user.update_column(:avatar_data, { id: 'new.png', storage: 'cache', metadata: {} }.to_json)
          attacher.record.reload

          expect(attacher.lambda_save('context' => context, 'original' => original)).to be(false)
          expect(saved_avatar.id).to eql('new.png')
        end

        it 'returns false for a second result, and keeps the first one' do
          attacher
          User.find(user.id).avatar_attacher.lambda_save('context' => context, 'original' => original)
          second = original.merge('id' => 'second.png')

          saved = attacher.record.with_lock { attacher.lambda_save('context' => context, 'original' => second) }

          expect(saved).to be(false)
          expect(saved_avatar.id).to eql(original['id'])
        end

        it 'stores the result while the record holds the file that the function got' do
          attacher.record.reload

          expect(attacher.lambda_save('context' => context, 'original' => original)).to be(true)
          expect(saved_avatar.storage_key).to be(:store)
        end
      end

      context 'when the result is the file data itself' do
        it 'stores this data, without the signing key and the context' do
          user.avatar_attacher.lambda_save(original.merge('context' => context))

          expect(JSON.parse(User.find(user.id).avatar_data)).to eql(original.merge('metadata' => metadata))
        end
      end

      context 'when the result has no file data' do
        it 'raises an error and keeps the cached file in the record' do
          cached_data = original.merge('storage' => 'cache').to_json
          user.update_column(:avatar_data, cached_data)
          attacher = User.find(user.id).avatar_attacher

          expect { attacher.lambda_save('context' => context) }
            .to raise_error(Shrine::Plugins::AwsLambda::Error, 'The Lambda result has no file data!')
          expect(User.find(user.id).avatar_data).to eql(cached_data)
        end

        # The `versions` plugin loads each of these results as a hash that holds no file.
        [{ 'errors' => [] }, { 'versions' => [{ 'size40' => {} }] }].each do |result|
          it "raises an error for the result #{result.inspect}" do
            expect { user.avatar_attacher.lambda_save(result.merge('context' => context)) }
              .to raise_error(Shrine::Error)
          end
        end
      end

      # Shrine writes the data that it cannot load, with the signing key, into the message of its error.
      context 'when the attacher cannot load the file data of the result' do
        it 'raises an error with the backtrace of the error of Shrine, and without its text or a cause' do
          result = { 'context' => context, 'original' => original.except('storage') }

          expect { user.avatar_attacher.lambda_save(result) }.to raise_error(
            an_instance_of(Shrine::Plugins::AwsLambda::Error)
              .and(having_attributes(message:   'The file data of the Lambda result is not valid (Shrine::Error)',
                                     backtrace: start_with(a_string_including('shrine/uploaded_file.rb')),
                                     cause:     nil))
          )
        end
      end

      context 'when the column serializer of the application raises an error' do
        it 'raises that error' do
          serializer = Class.new do
            def self.load(text) = JSON.parse(text)
            def self.dump(_data) = raise(IOError, 'The key service does not answer')
          end
          attacher = User.find(user.id).avatar_attacher(column_serializer: serializer)

          expect { attacher.lambda_save('context' => context, 'original' => original) }.to raise_error(IOError)
        end
      end

      context 'when the result has versions' do
        let(:size40) do
          { 'storage' => 'store', 'id' => 'user/1/avatar/size40-d46bd213658257d4913247d62d74760f.png.jpg',
            'metadata' => {} }
        end

        it 'stores the data of each version, and the original file without the signing key' do
          user.avatar_attacher.lambda_save('context'  => context,
                                           'versions' => [{ 'size40' => size40 }, { 'original' => original }])

          expect(saved_avatar.keys).to eql(%i[size40 original])
          expect(saved_avatar[:size40].id).to eql(size40['id'])
          expect(saved_avatar[:original].id).to eql(original['id'])
          expect(saved_avatar[:original].metadata).to eql(metadata)
        end

        it 'leaves each version of the result in its own hash' do
          versions = [{ 'size40' => size40 }, { 'original' => original }]
          user.avatar_attacher.lambda_save('context' => context, 'versions' => versions)

          expect(versions.map(&:keys)).to eql([['size40'], ['original']])
        end

        it 'stores the other versions when the function could not make one' do
          user.avatar_attacher.lambda_save('context'  => context,
                                           'versions' => [nil, { 'size40' => size40 }, nil, { 'original' => original }])

          expect(saved_avatar.keys).to eql(%i[size40 original])
        end

        it 'removes the signing key from the metadata of each version' do
          version = size40.merge('metadata' => { 'key' => 'big_secret' })
          user.avatar_attacher.lambda_save('context'  => context,
                                           'versions' => [{ 'size40' => version }, { 'original' => original }])

          expect(saved_avatar[:size40].metadata).to eql({})
          expect(saved_avatar[:original].metadata).to eql(metadata)
        end

        it 'removes the signing key from the metadata of a version inside another hash or array' do
          version = size40.merge('metadata' => { 'key' => 'big_secret' })
          # The version in the array has a metadata hash of its own.
          page = size40.merge('metadata' => { 'key' => 'big_secret' })
          versions = [{ 'thumbs' => { 'small' => version } }, { 'pages' => [page] }, { 'original' => original }]
          user.avatar_attacher.lambda_save('context' => context, 'versions' => versions)

          expect(User.find(user.id).avatar_data).not_to include('big_secret')
          expect(saved_avatar[:thumbs][:small].id).to eql(size40['id'])
        end

        it 'stores the versions of a result with no original file' do
          user.avatar_attacher.lambda_save('context' => context, 'versions' => [{ 'size40' => size40 }])

          expect(saved_avatar.keys).to eql(%i[size40])
        end

        it 'refuses the same callback request after the save' do
          user.update_column(:avatar_data, { id: 'cached.png', storage: 'cache', metadata: {} }.to_json)
          body = { context:  lambda_context('User', user.id, 'cached.png'),
                   versions: [{ size40: size40 }, { original: original }] }.to_json
          headers = signed_headers(body, signing_key(body))
          attacher, result = LambdaUploader::Attacher.lambda_authorize(headers, body)
          attacher.lambda_save(result)

          expect(LambdaUploader::Attacher.lambda_authorize(headers, body)).to be(false)
        end
      end
    end

    # Each connection pool of Active Record has a query cache of its own. A write through the raw connection does not
    # clear that cache, like a write of another process.
    describe 'a model that reads the data of the attachment through another connection pool' do
      let(:aws_lambda_client) { Aws::Lambda::Client.new(stub_responses: { invoke: { status_code: 202 } }) }
      let(:cached) { { id: 'cached.png', storage: 'cache', metadata: {} } }
      let(:avatar_class) do
        base = stub_const('OtherDatabaseRecord', Class.new(ActiveRecord::Base) { self.abstract_class = true })
        base.establish_connection(adapter: 'sqlite3', database: ':memory:')
        base.connection.create_table(:avatars) { |t| t.text :data }
        stub_const('Avatar', Class.new(base))
      end

      before do
        allow_any_instance_of(LambdaUploader::Attacher).to receive_messages(function_available?: true,
                                                                            get_upload_options:  nil,
                                                                            lambda_client:       aws_lambda_client)
        user.save!
        avatar_class.create!(id: user.id, data: cached.to_json)
        user_class.define_method(:avatar_data) { Avatar.where(id: id).pick(:data) }
      end

      after { OtherDatabaseRecord.remove_connection }

      def replace_the_file_through_the_raw_connection
        other = cached.merge(id: 'other.png').to_json
        avatar_class.connection.raw_connection.execute("UPDATE avatars SET data = '#{other}'")
      end

      it 'raises an error and starts no function when the query cache of that pool holds older data' do
        ActiveRecord::Base.cache do
          avatar_class.cache do
            attacher = User.find(user.id).avatar_attacher
            replace_the_file_through_the_raw_connection

            expect { attacher.lambda_process }
              .to raise_error(Shrine::Plugins::AwsLambda::Error, /does not hold this file/)
          end
        end
        expect(aws_lambda_client.api_requests).to be_empty
      end

      it 'stores no result when the query cache of that pool holds older data' do
        stored = { 'id' => 'stored.png', 'storage' => 'store', 'metadata' => {} }
        saved = ActiveRecord::Base.cache do
          avatar_class.cache do
            attacher = User.find(user.id).avatar_attacher
            replace_the_file_through_the_raw_connection

            attacher.lambda_save('context' => { 'file' => %w[cache cached.png] }, 'original' => stored)
          end
        end

        expect(saved).to be(false)
        expect(User.find(user.id).read_attribute(:avatar_data)).to be_nil
      end

      # One block inside another for each pool needs a stack that grows with the number of pools. The stub of
      # `connection_pool_list` returns a list that holds one pool 20,000 times, which costs less time than 20,000
      # pools.
      it 'starts the function for an application with 20,000 connection pools, and leaves each query cache on' do
        pool = avatar_class.connection_pool
        allow(user_class.connection_handler).to receive(:connection_pool_list).and_return(Array.new(20_000, pool))

        avatar_class.cache do
          User.find(user.id).avatar_attacher.lambda_process

          expect(pool.query_cache_enabled).to be(true)
        end
        expect(aws_lambda_client.api_requests.size).to be(1)
      end

      it 'leaves each query cache off when it was off before the call' do
        User.find(user.id).avatar_attacher.lambda_process

        expect(user_class.connection_pool.query_cache_enabled).to be(false)
        expect(avatar_class.connection_pool.query_cache_enabled).to be(false)
      end

      it 'turns a query cache on again when the record check raises an error' do
        attacher = User.find(user.id).avatar_attacher
        user_class.delete(user.id)

        avatar_class.cache do
          expect { attacher.lambda_process }.to raise_error(ActiveRecord::RecordNotFound)
          expect(avatar_class.connection_pool.query_cache_enabled).to be(true)
        end
      end
    end
  end
end
