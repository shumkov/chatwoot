import ReplyBox from '../ReplyBox.vue';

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
