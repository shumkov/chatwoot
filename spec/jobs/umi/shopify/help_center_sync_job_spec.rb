# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Umi::Shopify::HelpCenterSyncJob do
  let(:job_class) { 'Umi::Shopify::HelpCenterSyncJob'.constantize }
  let(:hook) do
    create(:integrations_hook, :shopify, settings: { 'scope' => 'read_content,write_content,read_translations,write_translations' })
  end
  let(:rest) { instance_double(ShopifyAPI::Clients::Rest::Admin) }
  let(:graphql) { instance_double(ShopifyAPI::Clients::Graphql::Admin) }
  let(:portal) { create(:portal, account: hook.account, slug: 'umi-help', config: { 'allowed_locales' => %w[en th], 'default_locale' => 'en' }) }
  let(:english) { create(:article, account: hook.account, portal: portal, title: 'FAQ 6', content: 'First version') }
  let(:thai) { create(:article, account: hook.account, portal: portal, locale: 'th', associated_article_id: english.id) }
  let(:attrs) { english.send(:umi_help_center_attrs, 'upserted').symbolize_keys }
  let!(:translation) { thai.send(:umi_help_center_attrs, 'upserted').symbolize_keys }
  let(:ownership) { { 6 => english.id } }
  let(:lookup_response) do
    nodes = (1..68).map do |id|
      { 'id' => "gid://shopify/Article/#{id}", 'handle' => "faq-#{id}", 'metafield' => { 'value' => ownership[id]&.to_s },
        'blog' => { 'id' => 'gid://shopify/Blog/1', 'handle' => 'help' } }
    end
    shopify_response(body: { 'data' => { 'articles' => { 'nodes' => nodes, 'pageInfo' => { 'hasNextPage' => false } } } })
  end
  let(:locale_response) { shopify_response(body: { 'data' => { 'shopLocales' => [{ 'locale' => 'th' }] } }) }

  def shopify_response(body: {}, code: 200, headers: {})
    ShopifyAPI::Clients::HttpResponse.new(body: body, code: code, headers: headers)
  end

  before do
    allow(Umi::Shopify::ClientFactory).to receive(:client_for).and_return(rest)
    allow(Umi::Shopify::ClientFactory).to receive(:graphql_client_for).and_return(graphql)
    allow(graphql).to receive(:query).with(query: /query HelpArticles/, variables: nil, response_as_struct: false).and_return(lookup_response)
    allow(graphql).to receive(:query).with(query: /query ShopLocales/, variables: nil, response_as_struct: false).and_return(locale_response)
    clear_enqueued_jobs
  end

  [404, 422].each do |code|
    it "tracks HTTP #{code} once without retrying" do
      error = ShopifyAPI::Errors::HttpResponseError.new(response: shopify_response(code: code))
      allow(graphql).to receive(:query).and_raise(error)
      tracker = instance_double(ChatwootExceptionTracker, capture_exception: true)
      allow(ChatwootExceptionTracker).to receive(:new).with(error, account: hook.account).and_return(tracker)

      expect { job_class.perform_now(translation) }.not_to have_enqueued_job(job_class)
      expect(tracker).to have_received(:capture_exception).once
    end
  end

  it 'honors a fractional Retry-After that exceeds the backoff' do
    response = shopify_response(code: 429, headers: { 'retry-after' => ['12.5'] })
    allow(graphql).to receive(:query).and_raise(ShopifyAPI::Errors::HttpResponseError.new(response: response))

    freeze_time do
      expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation).at(12.5.seconds.from_now)
    end
  end

  it 'uses polynomial backoff with jitter for a server error without Retry-After' do
    allow(graphql).to receive(:query).and_raise(ShopifyAPI::Errors::HttpResponseError.new(response: shopify_response(code: 503)))
    allow(Kernel).to receive(:rand).and_return(0.5)

    freeze_time do
      expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation).at(3.075.seconds.from_now)
      expect { perform_enqueued_jobs(at: 4.seconds.from_now, only: job_class) }
        .to have_enqueued_job(job_class).with(translation).at(19.2.seconds.from_now)
    end
  end

  it 'keeps backing off across 429s with a Retry-After shorter than the polynomial delay' do
    response = shopify_response(code: 429, headers: { 'retry-after' => ['2'] })
    allow(graphql).to receive(:query).and_raise(ShopifyAPI::Errors::HttpResponseError.new(response: response))
    allow(Kernel).to receive(:rand).and_return(0.5)

    freeze_time do
      expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation).at(3.075.seconds.from_now)
      clear_enqueued_jobs
      job = job_class.new(translation)
      job.executions = 1
      job.exception_executions = { '[Umi::Shopify::HelpCenterSyncJob::RetryableError]' => 1 }
      expect { job.perform_now }.to have_enqueued_job(job_class).with(translation).at(19.2.seconds.from_now)
    end
  end

  it 'retries a raw transport error' do
    allow(graphql).to receive(:query).and_raise(Net::ReadTimeout)

    expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation)
  end

  it 'retries a Shopify GraphQL throttle on the translation path' do
    result = shopify_response(body: { 'errors' => [{ 'message' => 'Throttled', 'extensions' => { 'code' => 'THROTTLED' } }] })
    allow(graphql).to receive(:query).with(query: /query HelpArticles/, variables: nil, response_as_struct: false).and_return(result)
    expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation)
  end

  it 'retries a translation whose English source has yet to reach Shopify' do
    translation[:root_id] = 100

    expect { job_class.perform_now(translation) }.to have_enqueued_job(job_class).with(translation)
  end

  it 'logs and tracks exhausted retries before re-raising to Sidekiq' do
    allow(graphql).to receive(:query).and_raise(Net::ReadTimeout)
    tracker = instance_double(ChatwootExceptionTracker, capture_exception: true)
    allow(ChatwootExceptionTracker).to receive(:new).and_return(tracker)
    allow(Rails.logger).to receive(:error)
    job = job_class.new(translation)
    job.exception_executions = { '[Umi::Shopify::HelpCenterSyncJob::RetryableError]' => 7 }

    expect { job.perform_now }.to raise_error(job_class::RetryableError, /Net::ReadTimeout/)
    assert_no_enqueued_jobs(only: job_class)
    expect(tracker).to have_received(:capture_exception).once
    expect(Rails.logger).to have_received(:error).with(/exhausted Shopify retries.*article #{thai.id}/).once
  end

  it 'syncs the current content when retrying an older edit' do
    job = job_class.new(attrs)
    job.executions = 1
    english.update!(content: 'Second version')

    expect(rest).to receive(:put).with(path: 'blogs/1/articles/6.json', body: { article: hash_including(body_html: /Second version/) })
    job.perform_now
  end

  it 'syncs the current unpublished state when retrying a publish' do
    job = job_class.new(attrs.stringify_keys)
    job.executions = 1
    english.update!(status: :draft)

    expect(rest).to receive(:put).with(path: 'blogs/1/articles/6.json', body: { article: hash_including(published: false) })
    job.perform_now
  end

  it 'skips an update retry when the article has been deleted' do
    job = job_class.new(attrs)
    job.executions = 1
    english.destroy!

    expect(graphql).not_to receive(:query)
    job.perform_now
  end

  it 'skips an update retry when the article has left the configured portal' do
    job = job_class.new(attrs)
    job.executions = 1
    portal.update!(slug: 'another-help-center')

    expect(graphql).not_to receive(:query)
    job.perform_now
  end

  it 'keeps the delete payload on retry after the article has gone' do
    job = job_class.new(attrs.merge(event: 'deleted'))
    job.executions = 1
    english.destroy!
    redirect = shopify_response(body: { 'redirects' => [{ 'target' => '/pages/help' }] })
    allow(rest).to receive(:get).with(path: 'redirects.json', query: { path: '/blogs/help/faq-6', limit: 1 }).and_return(redirect)

    expect(rest).to receive(:delete).with(path: 'blogs/1/articles/6.json')
    job.perform_now
  end

  context 'when a batch of articles is edited' do
    let(:sources) do
      [english] + [16, 44].map { |id| create(:article, account: hook.account, portal: portal, title: "FAQ #{id}") }
    end
    let(:translations) do
      [thai] + sources.drop(1).map do |source|
        create(:article, account: hook.account, portal: portal, locale: 'th', associated_article_id: source.id)
      end
    end
    let(:ownership) { [6, 16, 44].zip(sources.map(&:id)).to_h }

    it 'syncs three English edits and three translations from one batch after more throttles than Sidekiq would retry' do
      ids = ownership.keys
      throttled = ShopifyAPI::Errors::HttpResponseError.new(response: shopify_response(code: 429, headers: { 'retry-after' => ['2'] }))
      attempts = Hash.new(0)
      synced = { en: [], th: [] }

      ids.each do |id|
        allow(rest).to receive(:put).with(path: "blogs/1/articles/#{id}.json", body: { article: hash_including(id: id) }) do
          attempts[[:en, id]] += 1
          raise throttled if attempts[[:en, id]] <= 4

          synced[:en] << id
        end
      end
      content = { 'translatableContent' => [{ 'key' => 'title', 'digest' => 'title-digest' }], 'translations' => [] }
      allow(graphql).to receive(:query).with(query: /query ArticleTranslatableContent/, variables: anything, response_as_struct: false)
                                       .and_return(shopify_response(body: { 'data' => { 'translatableResource' => content } }))
      allow(graphql).to receive(:query).with(
        query: /mutation RegisterArticleTranslations/, variables: anything, response_as_struct: false
      ) do |**args|
        id = args.fetch(:variables).fetch(:resourceId).split('/').last.to_i
        attempts[[:th, id]] += 1
        raise throttled if attempts[[:th, id]] <= 4

        synced[:th] << id
        shopify_response(body: { 'data' => { 'translationsRegister' => { 'userErrors' => [] } } })
      end
      tracker = instance_double(ChatwootExceptionTracker, capture_exception: true)
      allow(ChatwootExceptionTracker).to receive(:new).and_return(tracker)
      allow(Kernel).to receive(:rand).and_return(0.0)

      articles = sources + translations
      clear_enqueued_jobs
      freeze_time do
        articles.each { |article| job_class.perform_later(article.send(:umi_help_center_attrs, 'upserted')) }
        [3, 18, 83, 258].each do |delay|
          perform_enqueued_jobs(only: job_class, at: Time.current)
          scheduled = enqueued_jobs.select { |job| job[:job] == job_class }.pluck(:at)
          expect(scheduled.length).to eq(6)
          expect(scheduled).to all(be_within(0.001).of(delay.seconds.from_now.to_f))
          travel delay.seconds
        end
        perform_enqueued_jobs(only: job_class, at: Time.current)
      end

      expect(synced).to eq(en: ids, th: ids)
      expect(attempts.values).to all(eq(5))
      expect(graphql).to have_received(:query).with(query: /query HelpArticles/, variables: nil, response_as_struct: false).exactly(30).times
      expect(tracker).not_to have_received(:capture_exception)
      assert_no_enqueued_jobs(only: job_class)
    end
  end
end
