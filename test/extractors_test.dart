import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkdrop/services/extractors/extracted_media.dart';
import 'package:linkdrop/services/extractors/facebook_extractor.dart';
import 'package:linkdrop/services/extractors/generic_web_extractor.dart';
import 'package:linkdrop/services/extractors/media_extractor_registry.dart';
import 'package:linkdrop/services/extractors/other_platforms_extractor.dart';
import 'package:linkdrop/services/extractors/reddit_extractor.dart';
import 'package:linkdrop/services/extractors/tiktok_extractor.dart';
import 'package:linkdrop/services/extractors/twitter_extractor.dart';
import 'package:linkdrop/services/extractors/youtube_extractor.dart';

void main() {
  group('YouTube URL parsing', () {
    test('extracts video id from watch, youtu.be, shorts, live, embed, music', () {
      expect(parseYouTubeVideoId('https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://youtu.be/dQw4w9WgXcQ?si=abc'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://www.youtube.com/shorts/dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://www.youtube.com/live/dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://music.youtube.com/watch?v=dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://www.youtube.com/embed/dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
      expect(parseYouTubeVideoId('https://www.youtube.com/@channel'), isNull);
      expect(parseYouTubeVideoId('https://example.com/watch?v=dQw4w9WgXcQ'), isNull);
    });
  });

  group('Facebook HTML parser', () {
    test('extracts HD and SD progressive streams + metadata', () {
      const html = '''
        <html>
          <head>
            <meta property="og:title" content="Cool Video | Facebook" />
            <meta property="og:image" content="https://scontent.fbcdn.net/thumb.jpg" />
          </head>
          <body>
            <script>
              {"browser_native_hd_url":"https:\\/\\/video.fbcdn.net\\/hd.mp4?a=1\\u0026b=2",
               "browser_native_sd_url":"https:\\/\\/video.fbcdn.net\\/sd.mp4"}
            </script>
          </body>
        </html>
      ''';
      final parsed = parseFacebookHtml(html, 'https://www.facebook.com/watch/?v=123');
      expect(parsed.title, 'Cool Video');
      expect(parsed.thumbnailUrl, 'https://scontent.fbcdn.net/thumb.jpg');
      expect(parsed.variants, hasLength(2));
      expect(parsed.variants[0].url, 'https://video.fbcdn.net/hd.mp4?a=1&b=2');
      expect(parsed.variants[1].url, 'https://video.fbcdn.net/sd.mp4');
    });

    test('parses embedded DASH XML and pairs best audio with video', () {
      const dashXml = r'<MPD><AdaptationSet>'
          r'<Representation width=\"1280\" height=\"720\" mimeType=\"video/mp4\" bandwidth=\"2000000\">'
          r'<BaseURL>https://video.fbcdn.net/v720.mp4</BaseURL></Representation>'
          r'<Representation mimeType=\"audio/mp4\" bandwidth=\"128000\">'
          r'<BaseURL>https://video.fbcdn.net/a128.m4a</BaseURL></Representation>'
          r'</AdaptationSet></MPD>';
      const html = '{"dash_manifest":"$dashXml"}';
      final parsed = parseFacebookHtml(html, 'https://www.facebook.com/reel/123');
      expect(parsed.variants, hasLength(1));
      expect(parsed.variants.first.url, 'https://video.fbcdn.net/v720.mp4');
      expect(parsed.variants.first.audioUrl, 'https://video.fbcdn.net/a128.m4a');
      expect(parsed.variants.first.needsMux, isTrue);
    });
  });

  group('TikTok HTML parser', () {
    test('extracts bitrateInfo variants and music track from rehydration JSON', () {
      final json = {
        '__DEFAULT_SCOPE__': {
          'webapp.video-detail': {
            'itemInfo': {
              'itemStruct': {
                'desc': 'Sunset timelapse',
                'author': {'uniqueId': 'creator1'},
                'video': {
                  'cover': 'https://p16.tiktokcdn.com/cover.jpg',
                  'bitrateInfo': [
                    {
                      'Bitrate': 900000,
                      'GearName': 'normal_540',
                      'PlayAddr': {
                        'Width': 540,
                        'Height': 960,
                        'DataSize': '123456',
                        'UrlList': ['https://v16.tiktokcdn.com/540.mp4'],
                      },
                    },
                    {
                      'Bitrate': 2500000,
                      'GearName': 'hd_1080',
                      'PlayAddr': {
                        'Width': 1080,
                        'Height': 1920,
                        'DataSize': '456789',
                        'UrlList': ['https://v16.tiktokcdn.com/1080.mp4'],
                      },
                    },
                  ],
                },
                'music': {'playUrl': 'https://sf16.tiktokcdn.com/audio.mp3'},
              },
            },
          },
        },
      };
      final html = '<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__">${jsonEncode(json)}</script>';
      final parsed = parseTikTokHtml(html, const {});
      expect(parsed.title, 'Sunset timelapse');
      expect(parsed.author, 'creator1');
      expect(parsed.items, hasLength(1));
      final variants = parsed.items.first.variants;
      expect(variants.first.url, 'https://v16.tiktokcdn.com/1080.mp4');
      expect(variants.any((v) => v.isAudioOnly && v.url.endsWith('.mp3')), isTrue);
    });

    test('extracts photo carousel posts', () {
      final json = {
        '__DEFAULT_SCOPE__': {
          'webapp.video-detail': {
            'itemInfo': {
              'itemStruct': {
                'desc': 'Photo dump',
                'imagePost': {
                  'images': [
                    {
                      'imageURL': {
                        'urlList': ['https://p16.tiktokcdn.com/1.jpg'],
                      },
                    },
                    {
                      'imageURL': {
                        'urlList': ['https://p16.tiktokcdn.com/2.jpg'],
                      },
                    },
                  ],
                },
              },
            },
          },
        },
      };
      final html = '<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__">${jsonEncode(json)}</script>';
      final parsed = parseTikTokHtml(html, const {});
      expect(parsed.items, hasLength(2));
      expect(parsed.items[0].bestVariant.url, 'https://p16.tiktokcdn.com/1.jpg');
      expect(parsed.items[1].bestVariant.url, 'https://p16.tiktokcdn.com/2.jpg');
    });
  });

  group('X / Twitter parsers', () {
    test('FxTwitter JSON sorts MP4 bitrates highest first and includes photos', () {
      final json = {
        'tweet': {
          'text': 'Check this launch clip https://t.co/abc',
          'author': {'screen_name': 'spacex'},
          'media': {
            'videos': [
              {
                'thumbnail_url': 'https://pbs.twimg.com/thumb.jpg',
                'variants': [
                  {'bitrate': 632000, 'content_type': 'video/mp4', 'url': 'https://video.twimg.com/vid/320x568/low.mp4'},
                  {'bitrate': 2176000, 'content_type': 'video/mp4', 'url': 'https://video.twimg.com/vid/720x1280/hd.mp4'},
                ],
              },
            ],
            'photos': [
              {'url': 'https://pbs.twimg.com/media/pic.jpg', 'width': 1200, 'height': 800},
            ],
          },
        },
      };
      final res = parseFxTwitterJson(json, '123456', 'https://x.com/spacex/status/123456');
      expect(res, isNotNull);
      expect(res!.author, '@spacex');
      expect(res.items, hasLength(2));
      expect(res.items[0].variants.first.url, 'https://video.twimg.com/vid/720x1280/hd.mp4');
      expect(res.items[1].bestVariant.url, 'https://pbs.twimg.com/media/pic.jpg');
    });

    test('Syndication JSON extracts video variants', () {
      final json = {
        'text': 'Demo clip',
        'user': {'screen_name': 'dev'},
        'mediaDetails': [
          {
            'type': 'video',
            'media_url_https': 'https://pbs.twimg.com/t.jpg',
            'video_info': {
              'variants': [
                {'bitrate': 832000, 'content_type': 'video/mp4', 'url': 'https://video.twimg.com/vid/640x360/a.mp4'},
                {'bitrate': 2560000, 'content_type': 'video/mp4', 'url': 'https://video.twimg.com/vid/1280x720/b.mp4'},
              ],
            },
          },
        ],
      };
      final res = parseSyndicationTweetJson(json, '999', 'https://x.com/dev/status/999');
      expect(res, isNotNull);
      expect(res!.items.single.bestVariant.url, 'https://video.twimg.com/vid/1280x720/b.mp4');
    });

    test('twitterSyndicationToken produces deterministic alphanumeric token', () {
      final token = twitterSyndicationToken('1548602399862013953');
      expect(token, isNotEmpty);
      expect(RegExp(r'^[a-z0-9]+$').hasMatch(token), isTrue);
    });
  });

  group('Reddit & Pinterest parsers', () {
    test('parseRedditGallery extracts ordered images', () {
      final post = {
        'gallery_data': {
          'items': [
            {'media_id': 'a'},
            {'media_id': 'b'},
          ],
        },
        'media_metadata': {
          'a': {
            'm': 'image/png',
            's': {'u': 'https://preview.redd.it/a.png?width=100&amp;s=1', 'x': 800, 'y': 600},
          },
          'b': {
            'm': 'image/jpeg',
            's': {'u': 'https://preview.redd.it/b.jpg', 'x': 1200, 'y': 900},
          },
        },
      };
      final items = parseRedditGallery(post, 'My Gallery');
      expect(items, hasLength(2));
      expect(items[0].bestVariant.url, 'https://preview.redd.it/a.png?width=100&s=1');
      expect(items[0].bestVariant.extension, 'png');
      expect(items[1].bestVariant.extension, 'jpg');
    });

    test('parsePinterestHtml finds MP4 video and falls back to original image', () {
      const videoHtml = '<meta property="og:title" content="DIY" />{"url":"https:\\/\\/v1.pinimg.com\\/videos\\/hd.mp4"}';
      final v = parsePinterestHtml(videoHtml);
      expect(v.variants.single.url, 'https://v1.pinimg.com/videos/hd.mp4');

      const imgHtml = '<img src="https://i.pinimg.com/originals/ab/cd/ef/pic.jpg">';
      final img = parsePinterestHtml(imgHtml);
      expect(img.variants.single.url, 'https://i.pinimg.com/originals/ab/cd/ef/pic.jpg');
    });
  });

  group('Generic web extractor & cloud rewrites', () {
    test('rewrites Google Drive and Dropbox share links to direct downloads', () {
      expect(
        rewriteCloudShareUrl('https://drive.google.com/file/d/1AbC_dEf123/view?usp=sharing'),
        'https://drive.usercontent.google.com/download?id=1AbC_dEf123&export=download&confirm=t',
      );
      expect(
        rewriteCloudShareUrl('https://www.dropbox.com/s/xyz/file.zip?dl=0'),
        'https://www.dropbox.com/s/xyz/file.zip?dl=1',
      );
    });

    test('parses HTML5 video, JSON-LD VideoObject, HLS, and embedded YouTube iframes', () {
      const html = '''
        <html>
          <head>
            <title>Sample News Story</title>
            <script type="application/ld+json">
              {"@type":"VideoObject","contentUrl":"https://cdn.site.com/clip_1080p.mp4"}
            </script>
          </head>
          <body>
            <video><source src="/media/stream.m3u8" /></video>
            <iframe src="https://www.youtube.com/embed/dQw4w9WgXcQ"></iframe>
          </body>
        </html>
      ''';
      final parsed = parseGenericHtml(html, 'https://news.site.com/article/1');
      expect(parsed.title, 'Sample News Story');
      expect(parsed.variants.first.url, 'https://cdn.site.com/clip_1080p.mp4');
      expect(parsed.variants.first.height, 1080);
      expect(parsed.variants.any((v) => v.isHls && v.url == 'https://news.site.com/media/stream.m3u8'), isTrue);
      expect(parsed.embeddedPlayerUrls, ['https://www.youtube.com/embed/dQw4w9WgXcQ']);
    });

    test('detectPlatformName and sanitizeFileName', () {
      expect(detectPlatformName('https://youtu.be/abc'), 'YouTube');
      expect(detectPlatformName('https://fb.watch/xyz/'), 'Facebook');
      expect(detectPlatformName('https://vm.tiktok.com/123'), 'TikTok');
      expect(detectPlatformName('https://x.com/u/status/1'), 'X');
      expect(detectPlatformName('https://www.reddit.com/r/pics/comments/1/'), 'Reddit');
      expect(sanitizeFileName('  foo/bar:baz*?.mp4  '), 'foo bar baz .mp4');
      expect(buildDownloadFileName(baseName: 'My Video.mp4', extension: 'mp4'), 'My Video.mp4');
      expect(buildDownloadFileName(baseName: 'Post', extension: 'jpg', slideIndex: 2), 'Post_2.jpg');
    });
  });
}
