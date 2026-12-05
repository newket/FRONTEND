
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:newket/config/error_interceptor.dart';
import 'package:newket/model/auth_model.dart';
import 'package:newket/view/login/screen/login_screen.dart';

const FlutterSecureStorage _storage = FlutterSecureStorage();

// 모든 authDio 인스턴스가 공유하는 재발급 Future
Future<ReissueResponse>? _refreshFuture;

// 중복 로그아웃 및 로그인 화면 이동 방지
bool _isLoggingOut = false;

/// 로그인 성공 후 호출
/// 다음 인증 세션에서 로그아웃 처리가 정상적으로 동작하도록 초기화
void resetAuthStateAfterLogin() {
  _isLoggingOut = false;
  _refreshFuture = null;
}

/// Access Token 만료 응답인지 확인
bool _isAccessTokenExpired(DioException error) {
  // if (error.response?.statusCode != 401) {
  //   return false;
  // }
  //
  // final data = error.response?.data;
  //
  // if (data is Map) {
  //   return data['code'] == 'ACCESS_TOKEN_EXPIRED';
  // }
  //
  // return false;
  if(error.response?.statusCode ==500){
    return true;
  }else{
    return false;
  }
}

/// 실제 토큰 재발급 요청
Future<ReissueResponse> _requestNewTokens() async {
  final refreshToken = await _storage.read(key: 'REFRESH_TOKEN');

  if (refreshToken == null) {
    throw Exception('Refresh Token이 없습니다.');
  }

  // 재발급 전용 Dio: 인증 Interceptor를 사용하지 않음
  final refreshDio = Dio(
    BaseOptions(
      baseUrl: dotenv.get('BASE_URL'),
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 20),
    ),
  );

  final requestBody = ReissueRequest(refreshToken).toJson();

  final response = await refreshDio.put(
    '/api/v1/auth/reissue',
    data: requestBody,
    options: Options(
      headers: {
        'Content-Type': 'application/json;charset=UTF-8',
      },
    ),
  );

  final responseBody = ReissueResponse.fromJson(response.data);

  // 두 토큰 모두 저장한 후 Future 완료
  await _storage.write(
    key: 'ACCESS_TOKEN',
    value: responseBody.accessToken,
  );

  await _storage.write(
    key: 'REFRESH_TOKEN',
    value: responseBody.refreshToken,
  );

  return responseBody;
}

/// 진행 중인 재발급 요청이 있으면 해당 Future를 공유
/// 없으면 새로운 재발급 요청 생성
Future<ReissueResponse> _refreshTokens() async {
  if (_refreshFuture != null) {
    return _refreshFuture!;
  }

  final future = _requestNewTokens();
  _refreshFuture = future;

  try {
    return await future;
  } finally {
    if (identical(_refreshFuture, future)) {
      _refreshFuture = null;
    }
  }
}

/// 로그아웃 처리
Future<void> _logout(BuildContext context) async {
  if (_isLoggingOut) {
    return;
  }

  _isLoggingOut = true;

  await _storage.deleteAll();

  if (context.mounted) {
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        builder: (context) => const LoginScreen(),
      ),
          (route) => false,
    );
  }
}

Future<Dio> authDio(BuildContext context) async {
  final dio = Dio(
    BaseOptions(
      baseUrl: dotenv.get('BASE_URL'),
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 20),
    ),
  );

  dio.interceptors.clear();

  // 기존 에러 Interceptor 유지
  dio.interceptors.add(ErrorInterceptor(dio));

  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) async {
        // 매 요청마다 최신 Access Token 조회
        final accessToken = await _storage.read(key: 'ACCESS_TOKEN');

        if (accessToken == null) {
          return handler.reject(
            DioException(
              requestOptions: options,
              response: Response(
                requestOptions: options,
                statusCode: 401,
                data: 'AccessToken is missing',
              ),
              type: DioExceptionType.badResponse,
            ),
          );
        }

        options.headers['Authorization'] = 'Bearer $accessToken';

        return handler.next(options);
      },

      onError: (error, handler) async {
        final requestOptions = error.requestOptions;

        // Access Token 만료가 아니면 그대로 에러 전달
        if (!_isAccessTokenExpired(error)) {
          return handler.next(error);
        }

        // 이미 한 번 재시도한 요청이면 무한 재시도 방지
        if (requestOptions.extra['retried'] == true) {
          return handler.next(error);
        }

        ReissueResponse responseBody;

        // 1. 토큰 재발급
        try {
          // 동시에 여러 요청이 들어와도 하나의 Future를 공유
          responseBody = await _refreshTokens();
        } catch (e) {
          // 재발급 자체가 실패한 경우에만 로그아웃
          await _logout(context);
          return handler.next(error);
        }

        // 2. 기존 요청 재시도 표시
        requestOptions.extra['retried'] = true;

        // 새 Access Token으로 Authorization 갱신
        requestOptions.headers['Authorization'] =
        'Bearer ${responseBody.accessToken}';

        // 3. 기존 요청 재실행
        try {
          final retryResponse = await dio.fetch<dynamic>(
            requestOptions,
          );

          return handler.resolve(retryResponse);
        } on DioException catch (retryError) {
          // 재시도한 API가 실패해도 로그아웃하지 않음
          return handler.reject(retryError);
        }
      },
    ),
  );

  return dio;
}
