import { flushPromises, mount } from '@vue/test-utils';
import Reauthorize from '../Reauthorize.vue';

describe('Google Reauthorize', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    window.history.replaceState(null, '', '/');
  });

  it('posts the clicked inbox ID when the reconnect banner button is clicked', async () => {
    const accountId = 1001;
    const inbox = {
      id: 1002,
      email: 'public-inbox@example.com',
      imap_login: 'reader@example.com',
      imap_enabled: true,
    };
    window.history.replaceState(
      null,
      '',
      `/app/accounts/${accountId}/settings/inboxes/${inbox.id}`
    );
    const post = vi
      .fn()
      .mockResolvedValue({ data: { url: '#google-consent' } });
    vi.stubGlobal('axios', { post });
    const wrapper = mount(Reauthorize, { props: { inbox } });

    await wrapper.get('button').trigger('click');
    await flushPromises();

    expect(post).toHaveBeenCalledWith(
      `/api/v1/accounts/${accountId}/google/authorization`,
      { email: inbox.imap_login, inbox_id: inbox.id }
    );
    wrapper.unmount();
  });
});
