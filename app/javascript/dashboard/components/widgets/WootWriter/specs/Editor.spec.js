import { shallowMount } from '@vue/test-utils';
import { createStore } from 'vuex';
import Editor from '../Editor.vue';

vi.mock('dashboard/composables/useCaptain', () => ({
  useCaptain: () => ({ captainTasksEnabled: { value: false } }),
}));

describe('Editor state', () => {
  it('updates the rendered placeholder when the reply editor becomes disabled', async () => {
    const wrapper = shallowMount(Editor, {
      props: { placeholder: 'Write a reply', focusOnMount: false },
      global: {
        plugins: [createStore({})],
      },
    });

    try {
      expect(wrapper.get('.ProseMirror').attributes('contenteditable')).toBe(
        'true'
      );
      expect(
        wrapper.get('[data-placeholder]').attributes('data-placeholder')
      ).toBe('Write a reply');
      await wrapper.setProps({
        disabled: true,
        placeholder: 'Send an approved WhatsApp template to reply.',
      });
      expect(wrapper.get('.ProseMirror').attributes('contenteditable')).toBe(
        'false'
      );
      expect(
        wrapper.get('[data-placeholder]').attributes('data-placeholder')
      ).toBe('Send an approved WhatsApp template to reply.');
    } finally {
      wrapper.unmount();
    }
  });

  it('keeps focus at the end of a saved draft when switching to an enabled editor', async () => {
    const wrapper = shallowMount(Editor, {
      attachTo: document.body,
      props: { disabled: true, editorId: 'closed-conversation' },
      global: { plugins: [createStore({})] },
    });

    try {
      await wrapper.setProps({
        disabled: false,
        editorId: 'open-conversation',
        modelValue: 'Saved reply',
      });
      const focused =
        document.activeElement === wrapper.get('.ProseMirror').element;

      await wrapper.setProps({ updateSelectionWith: 'X' });

      expect({
        focused,
        content: wrapper.emitted('update:modelValue').at(-1)[0],
      }).toEqual({ focused: true, content: 'Saved replyX' });
    } finally {
      wrapper.unmount();
    }
  });
});
