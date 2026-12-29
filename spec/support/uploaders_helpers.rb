# frozen_string_literal: true

module UploadersHelpers
  def configure_uploader_class(uploader)
    uploader.plugin :activerecord
    uploader.plugin :backgrounding
    uploader.plugin :aws_lambda, settings

    uploader::Attacher.promote_block do |attacher|
      uploader::Attacher.lambda_process(
        "#{uploader.name}::Attacher", attacher.record.class.name, attacher.record.id, attacher.name, attacher.file_data
      )
    end

    Shrine.storages[:store] = s3(bucket: 'store')
    Shrine.storages[:cache] = s3(bucket: 'cache')
    configure_shrine_options(uploader)
    uploader.storages[:store] = s3(bucket: 'store')
    uploader.storages[:cache] = s3(bucket: 'cache')

    configure_active_record
  end

  # `lambda_process` reads the function list and the default callback URL from the options of `Shrine`, also for
  # another uploader class.
  def configure_shrine_options(uploader)
    Shrine.opts[:lambda_function_list] = lambda_functions('ImageResizeOnDemand')
    Shrine.opts[:callback_url] = uploader.opts[:callback_url]
  end

  # `Shrine.lambda_function_list` stores objects of this class, and `function_available?` reads their names.
  def lambda_functions(*names)
    names.map { |name| Aws::Lambda::Types::FunctionConfiguration.new(function_name: name) }
  end

  def s3(bucket: nil, **)
    Shrine::Storage::S3.new(bucket: bucket, stub_responses: true, **)
  end

  def configure_active_record
    ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
    ActiveRecord::Base.connection.create_table(:users) do |t|
      t.string :name
      t.text :avatar_data
    end
    ActiveRecord::Base.connection.create_table(:json_users) { |t| t.json :avatar_data }
  end
end
