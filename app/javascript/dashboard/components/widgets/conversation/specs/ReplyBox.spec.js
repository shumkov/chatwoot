import ReplyBox from '../ReplyBox.vue';
import { INBOX_TYPES } from 'dashboard/helper/inbox';
import { MESSAGE_TYPE } from 'shared/constants/messages';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';
import types from 'dashboard/store/mutation-types';

describe('ReplyBox WhatsApp reply window', () => {
  const incomingAt = 1796474400;
  const expiresAt = (incomingAt + 24 * 60 * 60) * 1000;
  const editor = {
    channelType: INBOX_TYPES.WHATSAPP,
    isAWhatsAppChannel: true,
    isOnPrivateNote: false,
    isPrivate: false,
    get whatsappLastIncomingAt() {
      return ReplyBox.computed.whatsappLastIncomingAt.call(this);
    },
    get expiredWhatsAppConversationId() {
      return ReplyBox.computed.expiredWhatsAppConversationId.call(this);
    },
  };
  const isEditorDisabled = vm => ReplyBox.computed.isEditorDisabled.call(vm);

  it('disables free text at expiry when can_reply remains true and history has no incoming message', () => {
    const vm = Object.create(editor);
    vm.currentChat = {
      id: 1,
      can_reply: true,
      whatsapp_last_incoming_at: incomingAt,
      messages: [{ message_type: MESSAGE_TYPE.OUTGOING }],
    };
    vm.currentTime = expiresAt - 1;
    expect(isEditorDisabled(vm)).toBe(false);

    vm.currentTime = expiresAt;
    expect(isEditorDisabled(vm)).toBe(true);
  });

  it('reopens the editor for a newer incoming message before a conversation refresh', () => {
    const vm = Object.create(editor);
    vm.currentTime = expiresAt;
    vm.currentChat = {
      id: 1,
      can_reply: true,
      whatsapp_last_incoming_at: incomingAt,
      messages: [
        { message_type: MESSAGE_TYPE.INCOMING, created_at: expiresAt / 1000 },
      ],
    };

    expect(isEditorDisabled(vm)).toBe(false);
  });

  it('keeps notes and the template picker available after the window closes', () => {
    const vm = Object.create(editor);
    vm.currentChat = {
      can_reply: false,
      whatsapp_last_incoming_at: incomingAt,
    };
    vm.currentTime = expiresAt;
    vm.$store = {
      getters: { 'inboxes/getWhatsAppTemplates': () => [{ name: 'approved' }] },
    };

    expect(ReplyBox.computed.showWhatsappTemplates.call(vm)).toBe(true);
    vm.isOnPrivateNote = true;
    expect(isEditorDisabled(vm)).toBe(false);
  });

  it.each(['', 'A draft'])(
    'marks the selected conversation closed at expiry with draft %j',
    message => {
      const vm = Object.assign(Object.create(editor), {
        currentChat: {
          id: 1,
          can_reply: true,
          whatsapp_last_incoming_at: incomingAt,
        },
        currentTime: expiresAt - 1,
        message,
        $store: { commit: vi.fn() },
      });

      expect(vm.expiredWhatsAppConversationId).toBeNull();
      vm.currentTime = expiresAt;
      ReplyBox.watch.expiredWhatsAppConversationId.handler.call(
        vm,
        vm.expiredWhatsAppConversationId
      );

      expect(vm.$store.commit).toHaveBeenCalledWith(
        types.SET_CONVERSATION_CAN_REPLY,
        { conversationId: 1, canReply: false }
      );
    }
  );
});

describe('ReplyBox pending send', () => {
  it('emits scroll and message events while delivery is pending', async () => {
    let finish;
    const delivery = new Promise(resolve => {
      finish = resolve;
    });
    const emit = vi.spyOn(emitter, 'emit');
    const vm = {
      $store: { dispatch: vi.fn().mockReturnValue(delivery) },
      removeFromDraft: vi.fn(),
      sendMessageAnalyticsData: vi.fn(),
    };

    const sending = ReplyBox.methods.sendMessage.call(vm, { private: false });
    try {
      expect(emit).toHaveBeenCalledWith(BUS_EVENTS.SCROLL_TO_MESSAGE);
      expect(emit).toHaveBeenCalledWith(BUS_EVENTS.MESSAGE_SENT);
    } finally {
      finish();
      await sending;
      emit.mockRestore();
    }
  });
});

describe('ReplyBox audio recorder', () => {
  it.each([true, false])(
    'follows file upload availability in private note mode (%s)',
    showFileUpload => {
      const visible = ReplyBox.computed.showAudioRecorder.call({
        isOnPrivateNote: true,
        showFileUpload,
      });

      expect(visible).toBe(showFileUpload);
    }
  );
});
