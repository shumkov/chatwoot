# frozen_string_literal: true

# UMI patch: runs one Help Center article change against Shopify, off the
# request/save path. Idempotent — safe to retry.
#
# The source locale becomes a Shopify article; every other locale the sync
# accepts becomes a translation of that article, which is a different API
# surface (GraphQL translationsRegister) and so a different service.
class Umi::Shopify::HelpCenterSyncJob < ApplicationJob
  queue_as :low

  class RetryableError < StandardError; end

  retry_on RetryableError, wait: :polynomially_longer, jitter: 0.15, attempts: 8 do |job, error|
    attrs = job.arguments.first.with_indifferent_access
    ChatwootExceptionTracker.new(error).capture_exception
    Rails.logger.error("[umi-hc-sync] exhausted Shopify retries for account #{attrs[:account_id]}, " \
                       "article #{attrs[:id]} (#{attrs[:event]}, #{attrs[:locale]}): #{error.message}")
    raise error
  end

  def perform(attrs)
    if executions > 1 && attrs.is_a?(Hash)
      attrs = retry_attrs(attrs)
      return if attrs.nil?
    end

    service = service_for(attrs)
    return log_unroutable(attrs) if service.nil?

    service.new(attrs).perform
  # Both services handle permanent HTTP failures before they reach the job.
  rescue ShopifyAPI::Errors::HttpResponseError, Umi::Shopify::HelpCenterGraphql::Throttled,
         Umi::Shopify::ArticleTranslationSyncService::SourceArticleMissing, *Umi::Shopify::ClientFactory::TRANSPORT_ERRORS => e
    raise RetryableError, "#{e.class}: #{e.message}"
  end

  # Rails' wait proc only receives the attempt count. retry_job also receives
  # the error, so Shopify's delay can set a minimum for the built-in backoff.
  def retry_job(options = {})
    cause = options[:error]&.cause
    retry_after = cause.response.retry_request_after if cause.is_a?(ShopifyAPI::Errors::HttpResponseError)
    super(retry_after ? options.merge(wait: [retry_after, options[:wait].to_f].max) : options)
  end

  private

  def retry_attrs(attrs)
    snapshot = attrs.with_indifferent_access
    return attrs if snapshot[:event] == 'deleted'

    # An edit or unpublish can occur during the retry delay. Use the same
    # eligibility and payload as a fresh article callback.
    article = Article.find_by(id: snapshot[:id], account_id: snapshot[:account_id])
    return unless article&.send(:umi_help_center_syncable?)

    article.send(:umi_help_center_attrs, article.published? ? 'upserted' : 'unpublished')
  end

  # Three-way on purpose rather than "source, else translation". The two
  # mistakes are not symmetric: routing an unrecognised locale to the article
  # sync would mint a second Shopify article competing for the English handle,
  # which is the exact failure the old locale gate existed to prevent. Anything
  # this does not recognise is dropped with a log instead.
  def service_for(attrs)
    locale = attrs.is_a?(Hash) ? (attrs['locale'] || attrs[:locale]) : nil
    return Umi::Shopify::HelpCenterSyncService if Umi::Shopify::HelpCenterLocales.source?(locale)
    return Umi::Shopify::ArticleTranslationSyncService if Umi::Shopify::HelpCenterLocales.translation?(locale)

    nil
  end

  def log_unroutable(attrs)
    Rails.logger.warn("[umi-hc-sync] no service for locale #{attrs.try(:[], 'locale').inspect} " \
                      "(article #{attrs.try(:[], 'id')}) — dropped")
  end
end
