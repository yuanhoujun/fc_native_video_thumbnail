// Adapted for Flutter OHOS 3.22. Removed verbose logging.
// Copyright (c) 2026 Huawei Device Co., Ltd.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Contributor: lujiakang <lujiakang1@h-partners.com>
// Maintainer: lujiakang <lujiakang1@h-partners.com>

import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';

import media from '@ohos.multimedia.media';
import image from '@ohos.multimedia.image';
import common from '@ohos.app.ability.common';
import hilog from '@ohos.hilog';
import fs from '@ohos.file.fs';
import { BusinessError } from '@ohos.base';

const TAG = 'FcNativeVideoThumbnailPlugin';
const DOMAIN = 0xFF00;

interface Size {
  width: number;
  height: number;
}

interface VideoMeta {
  durationMs: number;
  width: number;
  height: number;
}

/** FcNativeVideoThumbnailPlugin **/
export default class FcNativeVideoThumbnailPlugin implements FlutterPlugin, MethodCallHandler {
  private channel: MethodChannel | null = null;
  private context: common.Context | null = null;

  constructor() {
  }

  getUniqueClassName(): string {
    return 'FcNativeVideoThumbnailPlugin'
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'fc_native_video_thumbnail');
    this.channel.setMethodCallHandler(this);
    this.context = binding.getApplicationContext();
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
      this.channel = null;
    }
    this.context = null;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'saveThumbnailToFile':
        this.handleSaveThumbnail(call, result, true);
        break;
      case 'saveThumbnailToBytes':
        this.handleSaveThumbnail(call, result, false);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  private handleSaveThumbnail(call: MethodCall, result: MethodResult, saveToFile: boolean): void {
    if (!this.context) {
      result.error('PluginError', 'Plugin context is not available', null);
      return;
    }

    try {
      const srcFile: string | undefined = call.argument('srcFile');
      const destFile: string | undefined = call.argument('destFile');
      const width: number | undefined = call.argument('width');
      const height: number | undefined = call.argument('height');
      const format: string | undefined = call.argument('format') || 'jpeg';
      const srcFileUri: boolean | undefined = call.argument('srcFileUri') || false;
      // Only fall back when quality is absent; keep 0 as a valid JPEG quality.
      const qualityArg: number | undefined = call.argument('quality');
      const qualityValue: number =
        (qualityArg === undefined || qualityArg === null) ? 90 : qualityArg;
      const atUs: number | undefined = call.argument('atUs');

      // Validate required arguments.
      if (!srcFile || width === undefined || height === undefined) {
        result.error('InvalidArguments', 'Missing required parameters', null);
        return;
      }
      if (saveToFile && !destFile) {
        result.error('InvalidArguments', 'Missing required parameter destFile', null);
        return;
      }

      // Clamp JPEG quality to [0, 100].
      const finalQuality: number = Math.max(0, Math.min(100, qualityValue));
      const finalFileType: string = format === 'png' ? 'image/png' : 'image/jpeg';

      const finalSrcFileUri: boolean = srcFileUri || false;
      // Frame time in microseconds; < 0 means unset (use mid-video in getVideoThumbnail).
      const finalAtUs: number = (atUs !== undefined && atUs >= 0) ? atUs : -1;

      this.processThumbnail(
        srcFile,
        saveToFile ? destFile! : '',
        width,
        height,
        finalSrcFileUri,
        finalFileType,
        finalQuality,
        finalAtUs,
        saveToFile,
        result
      );
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Save video thumbnail error: ${JSON.stringify(err)}`);
      result.error('PluginError', (err as BusinessError).message, null);
    }
  }

  private async processThumbnail(
    srcFile: string,
    destFile: string,
    width: number,
    height: number,
    srcFileUri: boolean,
    fileType: string,
    quality: number,
    atUs: number,
    saveToFile: boolean,
    result: MethodResult
  ): Promise<void> {
    let thumbnail: image.PixelMap | null = null;
    try {
      let filePath: string = srcFile;
      if (srcFileUri) {
        filePath = this.convertUriToPath(srcFile);
      }

      thumbnail = await this.getVideoThumbnail(filePath, width, height, atUs);
      if (!thumbnail) {
        hilog.error(DOMAIN, TAG, 'Failed to generate video thumbnail');
        result.success(saveToFile ? false : null);
        return;
      }

      // Pack thumbnail into encoded image bytes.
      const data: ArrayBuffer = await this.packThumbnail(thumbnail, fileType, quality);
      if (saveToFile) {
        // Persist thumbnail to destFile.
        const success: boolean = await this.writeBufferToFile(destFile, data);
        result.success(success);
      } else {
        // Return thumbnail as a byte array.
        result.success(new Uint8Array(data));
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Process video thumbnail error: ${JSON.stringify(err)}`);
      result.error('PluginError', (err as BusinessError).message, null);
    } finally {
      // Release PixelMap that is no longer needed.
      if (thumbnail) {
        await thumbnail.release();
      }
    }
  }

  private async getVideoThumbnail(
    filePath: string,
    width: number,
    height: number,
    atUs: number
  ): Promise<image.PixelMap | null> {
    let avImageGenerator: media.AVImageGenerator | null = null;
    let file: fs.File | null = null;

    try {
      // 1. Resolve duration/size via metadata (avoid a discarded probe-frame decode).
      // Open metadata fd before AVImageGenerator to avoid concurrent opens on the same path.
      const videoMeta: VideoMeta = await this.getVideoMeta(filePath);

      // 2. Create AVImageGenerator and open the source file.
      avImageGenerator = await media.createAVImageGenerator();
      file = await fs.open(filePath, fs.OpenMode.READ_ONLY);
      const fileStat: fs.Stat = fs.statSync(filePath);

      const avFileDescriptor: media.AVFileDescriptor = {
        fd: file.fd,
        offset: 0,
        length: fileStat.size
      };
      avImageGenerator.fdSrc = avFileDescriptor;

      // 3. Closest keyframe — align with Android OPTION_CLOSEST_SYNC.
      // NEXT_SYNC past EOF often throws "FetchFrameByTime failed" on API 17 devices.
      const queryOption = media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC;

      // 4. sizeToFit from true video display size (metadata); fall back to request box.
      const originWidth: number = videoMeta.width > 0 ? videoMeta.width : width;
      const originHeight: number = videoMeta.height > 0 ? videoMeta.height : height;
      const scaledSize: Size = this.sizeToFit(originWidth, originHeight, width, height);
      const param: media.PixelMapParams = {
        width: scaledSize.width,
        height: scaledSize.height,
      };

      // 5. Target frame time; when unset, use the middle of the video.
      // duration from metadata is typically milliseconds on OHOS.
      // Clamp into [0, duration-1ms]: requesting beyond EOF fails on some API 17 devices.
      const durationUs: number = videoMeta.durationMs > 0 ? videoMeta.durationMs * 1000 : -1;
      let targetTimeUs: number =
        atUs >= 0 ? atUs : (durationUs > 0 ? durationUs / 2 : 0);
      if (targetTimeUs < 0) {
        targetTimeUs = 0;
      }
      if (durationUs > 0) {
        const maxUs: number = Math.max(0, durationUs - 1000);
        if (targetTimeUs > maxUs) {
          hilog.warn(DOMAIN, TAG,
            `atUs=${targetTimeUs} exceeds durationUs=${durationUs}, clamp to ${maxUs}`);
          targetTimeUs = maxUs;
        }
      }

      try {
        return await avImageGenerator.fetchFrameByTime(targetTimeUs, queryOption, param);
      } catch (fetchErr) {
        // Match Android: soft-fail to null instead of PluginError for seek misses.
        hilog.error(DOMAIN, TAG, `FetchFrameByTime failed: ${JSON.stringify(fetchErr)}`);
        return null;
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Get video thumbnail error: ${JSON.stringify(err)}`);
      // ArkTS only allows throwing Error types (arkts-limited-throw).
      const businessError: BusinessError = err as BusinessError;
      const message: string = businessError.message || JSON.stringify(err);
      throw new Error(message);
    } finally {
      try {
        if (avImageGenerator) await avImageGenerator.release();
      } finally {
        if (file) fs.closeSync(file);
      }
    }
  }

  private async getVideoMeta(filePath: string): Promise<VideoMeta> {
    let avMetadataExtractor: media.AVMetadataExtractor | null = null;
    let file: fs.File | null = null;

    try {
      file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
      avMetadataExtractor = await media.createAVMetadataExtractor();

      const metaStat: fs.Stat = fs.statSync(filePath);
      const avFileDescriptor: media.AVFileDescriptor = {
        fd: file.fd,
        offset: 0,
        length: metaStat.size
      };
      avMetadataExtractor.fdSrc = avFileDescriptor;

      const metadata: media.AVMetadata = await avMetadataExtractor.fetchMetadata();

      const durationMs: number = Number(metadata.duration);
      let rawWidth: number = Number(metadata.videoWidth);
      let rawHeight: number = Number(metadata.videoHeight);
      const rotation: number = Number(metadata.videoOrientation);

      if (isNaN(rawWidth) || rawWidth <= 0) {
        rawWidth = 0;
      }
      if (isNaN(rawHeight) || rawHeight <= 0) {
        rawHeight = 0;
      }

      // Normalize orientation (align with Android getVideoDisplaySize).
      let displayWidth: number = rawWidth;
      let displayHeight: number = rawHeight;
      if (!isNaN(rotation) && (rotation === 90 || rotation === 270)) {
        displayWidth = rawHeight;
        displayHeight = rawWidth;
      }

      const meta: VideoMeta = {
        durationMs: isNaN(durationMs) ? 0 : durationMs,
        width: displayWidth,
        height: displayHeight,
      };
      return meta;
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Error getting video meta: ${error}`);
      const emptyMeta: VideoMeta = { durationMs: 0, width: 0, height: 0 };
      return emptyMeta;
    } finally {
      try {
        if (avMetadataExtractor) await avMetadataExtractor.release();
      } finally {
        if (file) fs.closeSync(file);
      }
    }
  }

  private sizeToFit(
    oldWidth: number,
    oldHeight: number,
    maxWidth: number,
    maxHeight: number
  ): Size {
    // 1. Compute width/height scale ratios.
    const widthRatio = maxWidth / oldWidth;
    const heightRatio = maxHeight / oldHeight;

    // 2. Use the smaller ratio so neither dimension exceeds the max size.
    const minAspectRatio = Math.min(widthRatio, heightRatio);

    // 3. Do not upscale: keep original size when already within bounds (same as Android).
    if (minAspectRatio >= 1) {
      return { width: oldWidth, height: oldHeight };
    }

    // 4. Scale proportionally and round to nearest integers.
    const scaledWidth = Math.round(oldWidth * minAspectRatio);
    const scaledHeight = Math.round(oldHeight * minAspectRatio);

    return { width: scaledWidth, height: scaledHeight };
  }

  private async packThumbnail(
    thumbnail: image.PixelMap,
    format: string,
    quality: number
  ): Promise<ArrayBuffer> {
    const imagePacker: image.ImagePacker = image.createImagePacker();
    try {
      const packOptions: image.PackingOption = {
        format: format,
        quality: quality
      };
      return await imagePacker.packToData(thumbnail, packOptions);
    } finally {
      await imagePacker.release();
    }
  }

  private async writeBufferToFile(
    destFile: string,
    data: ArrayBuffer
  ): Promise<boolean> {
    let file: fs.File | null = null;
    try {
      // CREATE|TRUNC: truncate when overwriting a larger existing file.
      file = await fs.open(
        destFile,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC
      );

      return (await fs.write(file.fd, data)) === data.byteLength;
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Failed to save thumbnail: ${JSON.stringify(err)}`);
      return false;
    } finally {
      if (file !== null) {
        try {
          await fs.close(file);
        } catch (closeErr) {
          hilog.error(DOMAIN, TAG, `Failed to close file: ${JSON.stringify(closeErr)}`);
        }
      }
    }
  }

  private convertUriToPath(uri: string): string {
    // Strip the file:// scheme when present.
    if (uri.startsWith('file://')) {
      return uri.substring(7);
    }
    return uri;
  }
}
