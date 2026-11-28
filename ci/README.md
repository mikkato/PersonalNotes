# GitHub Actions workflows
Токен gh на этой машине без scope `workflow`, поэтому GitHub отклоняет push файлов в `.github/`.
Файлы живут здесь. Чтобы включить CI, пользователю (или агенту с обновлённым токеном):
  gh auth refresh-scopes -s workflow
  mkdir -p .github/workflows && git mv ci/test.yml ci/hygiene.yml .github/workflows/ && git commit && git push
