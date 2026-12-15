import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkdrop/services/instagram_extractor.dart';
import 'package:linkdrop/utils/share_parser.dart';

void main() {
  test('shortcodeToMediaId matches the id Instagram reports', () {
    // oembed: media_id 2913440072144448240_25025320
    expect(shortcodeToMediaId('Chunk8-jurw'), '2913440072144448240');
    expect(shortcodeToMediaId('CDUMkliABpa'), '2365570995034528346');
  });

  test('instagramSlideIndex', () {
    expect(instagramSlideIndex('https://www.instagram.com/p/ABC/?img_index=3'), 3);
    expect(instagramSlideIndex('https://www.instagram.com/p/ABC/'), isNull);
    expect(instagramSlideIndex('https://www.instagram.com/p/ABC/?img_index=0'), isNull);
  });

  group('parseInstagramHtml', () {
    test('post page JSON (xig_polaris_media) picks the largest video', () {
      final data = {
        'require': [
          [
            'ScheduledServerJS',
            {
              '__bbox': {
                'result': {
                  'data': {
                    'xig_polaris_media': {
                      'if_not_gated_logged_out': {
                        'code': 'ABC',
                        'video_versions': [
                          {'type': 101, 'url': 'https://cdn/small.mp4', 'width': 360, 'height': 640},
                          {'type': 102, 'url': 'https://cdn/big.mp4', 'width': 720, 'height': 1280},
                        ],
                        'image_versions2': {
                          'candidates': [
                            {'url': 'https://cdn/thumb.jpg', 'width': 720, 'height': 1280},
                          ],
                        },
                      },
                    },
                  },
                },
              },
            },
          ],
        ],
      };
      final html = '<html><script type="application/json" data-sjs>${jsonEncode(data)}</script></html>';
      final media = parseInstagramHtml(html, 'ABC');
      expect(media, hasLength(1));
      expect(media.single.url, 'https://cdn/big.mp4');
      expect(media.single.isVideo, isTrue);
      expect(media.single.extension, 'mp4');
    });

    test('carousel of image + video', () {
      final node = {
        'code': 'CAR',
        'carousel_media': [
          {
            'image_versions2': {
              'candidates': [
                {'url': 'https://cdn/1.jpg', 'width': 1080, 'height': 1080},
                {'url': 'https://cdn/1s.jpg', 'width': 320, 'height': 320},
              ],
            },
          },
          {
            'video_versions': [
              {'url': 'https://cdn/2.mp4', 'width': 720, 'height': 720},
            ],
            'image_versions2': {
              'candidates': [
                {'url': 'https://cdn/2.jpg', 'width': 720, 'height': 720},
              ],
            },
          },
        ],
      };
      final html = '<script type="application/json">${jsonEncode({'x': node})}</script>';
      final media = parseInstagramHtml(html, 'CAR');
      expect(media.map((m) => m.url), ['https://cdn/1.jpg', 'https://cdn/2.mp4']);
      expect(media.map((m) => m.isVideo), [false, true]);
    });

    test('old GraphQL shape (xdt_shortcode_media with sidecar)', () {
      final json = {
        'data': {
          'xdt_shortcode_media': {
            'shortcode': 'OLD',
            'edge_sidecar_to_children': {
              'edges': [
                {
                  'node': {'display_url': 'https://cdn/a.jpg'},
                },
                {
                  'node': {'video_url': 'https://cdn/b.mp4', 'display_url': 'https://cdn/b.jpg'},
                },
              ],
            },
          },
        },
      };
      final media = mediaFromAnyJson(json, 'OLD');
      expect(media.map((m) => m.url), ['https://cdn/a.jpg', 'https://cdn/b.mp4']);
    });

    test('prefers the node whose code matches over related posts', () {
      final json = {
        'related': {
          'code': 'OTHER',
          'video_versions': [
            {'url': 'https://cdn/other.mp4'},
          ],
        },
        'post': {
          'code': 'MINE',
          'video_versions': [
            {'url': 'https://cdn/mine.mp4'},
          ],
        },
      };
      expect(mediaFromAnyJson(json, 'MINE').single.url, 'https://cdn/mine.mp4');
    });

    test('loose scan finds video_versions inside a script that is not JSON', () {
      const html =
          '<script>require("x").handle({"items":[{"video_versions":[{"url":"https:\\/\\/cdn\\/v.mp4","width":10,"height":10}]}]});</script>';
      expect(parseInstagramHtml(html, 'X').single.url, 'https://cdn/v.mp4');
    });

    test('og:video fallback', () {
      const html = '<meta property="og:video" content="https://cdn/og.mp4?a=1&amp;b=2" />';
      expect(parseInstagramHtml(html, 'X').single.url, 'https://cdn/og.mp4?a=1&b=2');
    });

    test('a page with no media gives nothing', () {
      expect(parseInstagramHtml('<html><body>Log in</body></html>', 'X'), isEmpty);
    });
  });

  test('readJsonValueAt handles nesting, strings with brackets and escapes', () {
    const s = 'x: {"a":"}]\\"","b":[1,{"c":2}]} tail';
    expect(readJsonValueAt(s, 2), '{"a":"}]\\"","b":[1,{"c":2}]}');
    expect(readJsonValueAt('"k": "v\\"x" ,', 4), '"v\\"x"');
    expect(readJsonValueAt('{"a":1', 0), isNull);
  });

  group('parseInstagramStoryItems & HTML', () {
    test('extracts target story from reels_media payload and preserves author', () {
      final json = {
        'reels_media': [
          {
            'id': '99999',
            'user': {'username': 'private_friend'},
            'items': [
              {
                'pk': '111111',
                'id': '111111_99999',
                'image_versions2': {
                  'candidates': [
                    {'url': 'https://cdn/story1.jpg', 'width': 1080, 'height': 1920},
                  ],
                },
              },
              {
                'pk': '222222',
                'id': '222222_99999',
                'video_versions': [
                  {'url': 'https://cdn/story2_sd.mp4', 'width': 480, 'height': 854},
                  {'url': 'https://cdn/story2_hd.mp4', 'width': 1080, 'height': 1920},
                ],
                'image_versions2': {
                  'candidates': [
                    {'url': 'https://cdn/story2_thumb.jpg', 'width': 1080, 'height': 1920},
                  ],
                },
              },
            ],
          },
        ],
      };

      final all = parseInstagramStoryItems(json);
      expect(all, hasLength(2));
      expect(all[0].url, 'https://cdn/story1.jpg');
      expect(all[0].isVideo, isFalse);
      expect(all[0].author, '@private_friend');
      expect(all[1].url, 'https://cdn/story2_hd.mp4');
      expect(all[1].isVideo, isTrue);
      expect(all[1].id, '222222');

      final matched = parseInstagramStoryItems(json, storyId: '222222');
      expect(matched, hasLength(1));
      expect(matched.single.url, 'https://cdn/story2_hd.mp4');

      expect(parseInstagramStoryItems(json, storyId: '999999'), isEmpty);
    });

    test('extracts highlight items from reels map and story HTML', () {
      final json = {
        'reels': {
          'highlight:179876': {
            'user': {'username': 'creator'},
            'items': [
              {
                'pk': '555',
                'video_versions': [
                  {'url': 'https://cdn/hl.mp4', 'width': 720, 'height': 1280},
                ],
              },
            ],
          },
        },
      };
      final html = '<html><script type="application/json">${jsonEncode(json)}</script></html>';
      final items = parseInstagramStoryHtml(html, storyId: '555');
      expect(items, hasLength(1));
      expect(items.single.url, 'https://cdn/hl.mp4');
      expect(items.single.author, '@creator');
    });
  });

  group('InstagramExtractor authenticated story flow', () {
    test('unauthenticated story request throws requiresAuth=true', () async {
      final extractor = InstagramExtractor(cookieProvider: () async => null);
      const story = InstagramStory(username: 'private_friend', storyId: '222222');
      await expectLater(
        extractor.extractStoryMedia(story),
        throwsA(
          isA<InstagramExtractException>().having((e) => e.requiresAuth, 'requiresAuth', isTrue),
        ),
      );
    });

    test('authenticated story request resolves media via /api/v1/media/{id}/info/', () async {
      final dio = Dio();
      dio.httpClientAdapter = _FakeAdapter((options) {
        expect(options.headers['Cookie'], contains('sessionid=valid_sess'));
        expect(options.headers['X-CSRFToken'], 'csrf123');
        if (options.uri.path == '/api/v1/media/222222/info/') {
          return _jsonResp({
            'items': [
              {
                'pk': '222222',
                'user': {'username': 'private_friend'},
                'video_versions': [
                  {'url': 'https://cdn/story222.mp4', 'width': 1080, 'height': 1920},
                ],
              },
            ],
          });
        }
        return _jsonResp({'status': 'fail'}, statusCode: 404);
      });

      final extractor = InstagramExtractor(
        dio: dio,
        cookieProvider: () async => 'sessionid=valid_sess; csrftoken=csrf123; ds_user_id=12345',
      );
      final media = await extractor.extractStoryMedia(
        const InstagramStory(username: 'private_friend', storyId: '222222'),
      );
      expect(media, hasLength(1));
      expect(media.single.url, 'https://cdn/story222.mp4');
      expect(media.single.author, '@private_friend');
    });

    test('private unfollowed account reports follow requirement without auth loop', () async {
      final dio = Dio();
      dio.httpClientAdapter = _FakeAdapter((options) {
        if (options.uri.path == '/api/v1/media/333333/info/') {
          return _jsonResp({'message': 'Not authorized to view user', 'status': 'fail'}, statusCode: 403);
        }
        if (options.uri.path == '/api/v1/users/web_profile_info/') {
          return _jsonResp({
            'data': {
              'user': {
                'id': '77777',
                'is_private': true,
                'followed_by_viewer': false,
              },
            },
          });
        }
        return _jsonResp({'status': 'fail'}, statusCode: 404);
      });

      final extractor = InstagramExtractor(
        dio: dio,
        cookieProvider: () async => 'sessionid=valid_sess; csrftoken=csrf123; ds_user_id=12345',
      );
      await expectLater(
        extractor.extractStoryMedia(const InstagramStory(username: 'locked_user', storyId: '333333')),
        throwsA(
          isA<InstagramExtractException>()
              .having((e) => e.requiresAuth, 'requiresAuth', isFalse)
              .having((e) => e.message, 'message', contains('must follow @locked_user')),
        ),
      );
    });

    test('expired session throws requiresAuth=true', () async {
      final dio = Dio();
      dio.httpClientAdapter = _FakeAdapter((_) {
        return _jsonResp({'message': 'login_required', 'require_login': true}, statusCode: 401);
      });

      final extractor = InstagramExtractor(
        dio: dio,
        cookieProvider: () async => 'sessionid=expired_sess; csrftoken=csrf123',
      );
      await expectLater(
        extractor.extractStoryMedia(const InstagramStory(username: 'friend', storyId: '444444')),
        throwsA(
          isA<InstagramExtractException>().having((e) => e.requiresAuth, 'requiresAuth', isTrue),
        ),
      );
    });
  });
}

ResponseBody _jsonResp(Object body, {int statusCode = 200}) => ResponseBody.fromBytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      statusCode,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this._handler);
  final ResponseBody Function(RequestOptions options) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => _handler(options);

  @override
  void close({bool force = false}) {}
}
