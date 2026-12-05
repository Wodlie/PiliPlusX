import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/live.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/search/search_type.dart';
import 'package:PiliPlus/models/search/result.dart';
import 'package:PiliPlus/models/search/suggest.dart';
import 'package:PiliPlus/models_new/dynamic/dyn_topic_pub_search/data.dart';
import 'package:PiliPlus/models_new/pagelist/page_item.dart';
import 'package:PiliPlus/models_new/pgc/pgc_info_model/result.dart';
import 'package:PiliPlus/models_new/search/search_rcmd/data.dart';
import 'package:PiliPlus/models_new/search/search_trending/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/dimension.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/request_identity_adapter.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/wbi_sign.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

abstract final class SearchHttp {
  // 获取搜索建议
  @pragma('vm:notify-debugger-on-exception')
  static Future<LoadingState<SearchSuggestModel>> searchSuggest({
    required String term,
  }) async {
    final res = await Request().get(
      Api.searchSuggest,
      queryParameters: await WbiSign.makSign({
        'term': term,
        'highlight': 0,
        'spmid': 333.1365,
        'web_location': 333.1365,
      }),
    );
    final resData = res.data;
    if (resData is Map && resData['code'] == 0) {
      try {
        return Success(SearchSuggestModel.fromJson(resData['data']['result']));
      } catch (_) {
        if (kDebugMode) rethrow;
      }
    }
    return const Error(null);
  }

  // 分类搜索
  @pragma('vm:notify-debugger-on-exception')
  static Future<LoadingState<R>> searchByType<R extends SearchNumData>({
    required SearchType searchType,
    required String keyword,
    required page,
    String? order,
    int? duration,
    int? tids,
    int? orderSort,
    int? userType,
    int? categoryId,
    int? pubBegin,
    int? pubEnd,
    String? gaiaVtoken,
    required ValueChanged<String> onSuccess,
  }) async {
    // 各搜索类型对应的接口（`综合` 走 searchAll）
    String api = searchType.api;
    // 港澳台分支必须在签名前定稿：w_rid 覆盖的 search_type 与实发参数不一致，
    // 服务端会按伪造请求判风控。
    String searchTypeName = searchType.name;
    if (searchType == SearchType.media_hk_bangumi) {
      if (Pref.apiHKUrl.isEmpty) {
        return const Error('请在 设置-其他设置-港澳台代理 中设置代理服务器');
      }
      searchTypeName = SearchType.media_bangumi.name;
      api = Pref.apiHKUrl + Api.searchByType;
    }
    final gaiaFields = RequestIdentityAdapter.preserveGaiaFields(
      gaiaVtoken: gaiaVtoken,
    );
    final params = await WbiSign.makSign({
      'search_type': searchTypeName,
      'keyword': keyword,
      'page': page,
      if (order != null && order.isNotEmpty) 'order': order,
      'duration': ?duration,
      'tids': ?tids,
      'order_sort': ?orderSort,
      'user_type': ?userType,
      'category_id': ?categoryId,
      'pubtime_begin_s': ?pubBegin,
      'pubtime_end_s': ?pubEnd,
      'page_size': 20,
      'platform': 'pc',
      'web_location': 1430654,
      ...gaiaFields,
    });
    final res = await Request().get(
      api,
      queryParameters: params,
      options: Options(
        headers: {
          ...RequestIdentityAdapter.gaiaCookieHeaders(
            gaiaVtoken: gaiaVtoken,
          ),
          'origin': 'https://search.bilibili.com',
          'referer':
              'https://search.bilibili.com/${params['search_type']}?keyword=${Uri.encodeFull(keyword)}',
          'user-agent': BrowserUa.pc,
        },
      ),
    );
    final resData = res.data;
    if (resData is Map) {
      if (resData['code'] == 0) {
        final Map<String, dynamic> dataData = resData['data'];
        final vVoucher = dataData['v_voucher'];
        if (vVoucher != null) {
          // RequestUtils.validate(vVoucher, onSuccess);
          return const Error('触发风控');
        }
        try {
          return Success(
            switch (searchType) {
              .all => SearchVideoData.fromSearchAll(dataData),
              .video => SearchVideoData.fromJson(dataData),
              .media_bangumi || .media_ft || .media_hk_bangumi =>
                SearchPgcData.fromJson(dataData),
              .live_room => SearchLiveData.fromJson(dataData),
              .bili_user => SearchUserData.fromJson(dataData),
              .article => SearchArticleData.fromJson(dataData),
            } as R,
          );
        } catch (e, s) {
          return Error('$e\n\n$s');
        }
      } else {
        return Error(resData['message'], code: resData['code']);
      }
    } else {
      return const Error('服务器错误');
    }
  }

  static Future<int?> ab2c({dynamic aid, dynamic bvid, int? part}) async {
    return (await ab2cWithDimension(aid: aid, bvid: bvid, part: part))?.cid;
  }

  static Future<PageItem?> ab2cWithDimension({
    dynamic aid,
    dynamic bvid,
    int? part,
  }) async {
    final res = await Request().get(
      Api.ab2c,
      queryParameters: {'aid': ?aid, 'bvid': ?bvid},
    );
    if (res.data['code'] == 0) {
      if (res.data['data'] case List list) {
        final target = part != null
            ? (list.getOrNull(part - 1) ?? list.firstOrNull)
            : list.firstOrNull;
        if (target != null) {
          return PageItem.fromJson(target);
        }
      }
      return null;
    } else {
      SmartDialog.showToast("ab2c error: ${res.data['message']}");
      return null;
    }
  }

  static Future<LoadingState<PgcInfoModel>> pgcInfo({
    dynamic seasonId,
    dynamic epId,
  }) async {
    final res = await Request().get(
      Api.pgcInfo,
      queryParameters: {
        'season_id': ?seasonId,
        'ep_id': ?epId,
      },
    );
    if (res.data['code'] == 0) {
      return Success(PgcInfoModel.fromJson(res.data['result']));
    } else {
      return Error(res.data['message']);
    }
  }

  static Future<LoadingState<PgcInfoModel>> pugvInfo({
    dynamic seasonId,
    dynamic epId,
  }) async {
    final res = await Request().get(
      Api.pugvInfo,
      queryParameters: {
        'season_id': ?seasonId,
        'ep_id': ?epId,
      },
    );
    if (res.data['code'] == 0) {
      return Success(PgcInfoModel.fromJson(res.data['data']));
    } else {
      return Error(res.data['message']);
    }
  }

  // static Future<LoadingState> episodeInfo({dynamic epId}) async {
  //   final res = await Request().get(
  //     Api.episodeInfo,
  //     queryParameters: {
  //       'ep_id': ?epId,
  //     },
  //   );
  //   if (res.data['code'] == 0) {
  //     return Success(res.data['data']);
  //   } else {
  //     return Error(res.data['message']);
  //   }
  // }

  static Future<LoadingState<SearchTrendingData>> searchTrending({
    int limit = 30,
    bool needsTop = false,
  }) async {
    final res = await Request().get(
      Api.searchTrending,
      queryParameters: {
        'limit': limit,
      },
    );
    if (res.data['code'] == 0) {
      return Success(
        SearchTrendingData.fromJson(res.data['data'], needsTop: needsTop),
      );
    } else {
      return Error(res.data['message']);
    }
  }

  static Future<LoadingState<SearchRcmdData>> searchRecommend() async {
    // 端点路由到推荐账号（见 ApiType.apiTypeSet），参数与身份头同源于它。
    final account = Accounts.get(AccountType.recommend);
    final res = await Request().get(
      Api.searchRecommend,
      queryParameters: <String, dynamic>{
        ...LiveHttp.appQueryFields(account.appRequestProfile, channel: true),
        'from': 2,
      },
      options: Options(
        headers: LiveHttp.appRequestHeaders(account),
        extra: {'account': account},
      ),
    );
    if (res.data['code'] == 0) {
      return Success(SearchRcmdData.fromJson(res.data['data']));
    } else {
      return Error(res.data['message']);
    }
  }

  static Future<LoadingState<TopicPubSearchData>> topicPubSearch({
    required String keywords,
    String content = '',
    required int pageNum,
  }) async {
    final res = await Request().get(
      Api.topicPubSearch,
      queryParameters: {
        'keywords': keywords,
        'content': content,
        if (pageNum == 1) ...{
          'page_size': 20,
          'page_num': 1,
        } else
          'offset': 20 * (pageNum - 1),
        'web_location': 333.1365,
      },
    );
    if (res.data['code'] == 0) {
      return Success(TopicPubSearchData.fromJson(res.data['data']));
    } else {
      return Error(res.data['message']);
    }
  }
}
