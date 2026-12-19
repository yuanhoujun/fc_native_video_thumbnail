import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('fc_native_video_thumbnail');
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  test('passes time as microseconds and requests JPEG by default', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'saveThumbnailToFile');
      expect(call.arguments['atUs'], 420000);
      expect(call.arguments['format'], 'jpeg');
      return true;
    });
    expect(
        await FcNativeVideoThumbnail().saveThumbnailToFile(
          srcFile: '/video.mp4',
          destFile: '/cover.jpg',
          width: 640,
          height: 640,
          at: FcVideoThumbnailTime(420, FcVideoThumbnailTimeUnit.milliseconds),
        ),
        isTrue);
  });
}
