import 'package:flutter_test/flutter_test.dart';

import 'package:personalnotes/llm/llm_client.dart';

void main() {
  group('baseCandidates (фолбэк /v1 для LiteLLM)', () {
    test('base без /v1 — сначала как есть, затем с /v1', () {
      expect(LlmClient.baseCandidates('https://host:443'),
          ['https://host:443', 'https://host:443/v1']);
    });
    test('base со слешем на конце — нормализуется', () {
      expect(LlmClient.baseCandidates('https://host/'),
          ['https://host', 'https://host/v1']);
    });
    test('base уже с /v1 — сначала он, затем без', () {
      expect(LlmClient.baseCandidates('https://host/v1'),
          ['https://host/v1', 'https://host']);
    });
    test('base с /v1 и слешем — нормализуется', () {
      expect(LlmClient.baseCandidates('https://host/v1/'),
          ['https://host/v1', 'https://host']);
    });
  });
}
