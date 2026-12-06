# GitHub Actions workflows

Файлы подключены: лежат в `.github/workflows/` (GitHub исполняет только их).
Каталог `ci/` оставлен как историческая заглушка.

Если workflow-файлы снова придётся держать вне `.github/` (токен gh без
scope `workflow` — GitHub отклонит push таких путей):
  gh auth refresh-scopes -s workflow
  mkdir -p .github/workflows && git mv ci/*.yml .github/workflows/ && git commit && git push
