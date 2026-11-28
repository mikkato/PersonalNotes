# Generated migration for PERF_RELIABILITY fixes (B5 tombstones, B6 history, B10 index).
#
# НЕОБРАТИМОСТЬ (review MINOR): forward-путь переводит Change.item на
# null=True/SET_NULL, и physical-delete начинает оставлять tombstone-строки
# (item IS NULL, id в item_id_snapshot). Откат этой миграции обязан такие
# строки УНИЧТОЖИТЬ: Change.item возвращается к NOT NULL, а sqlite-ребилд
# таблицы на NOT NULL-схему падает на NULL в item. Поэтому reverse-путь
# (_drop_tombstones) удаляет tombstones ДО восстановления NOT NULL — это
# потеря данных (история удалений после downgrade утрачена), downgrade не
# сохраняющий их честным способом не существует. Forward-путь при этом не
# меняется: RunPython вперёд — noop, схема и данные как раньше.
from django.db import migrations, models
import django.db.models.deletion


def _forward_noop(apps, schema_editor):
    """Forward намеренно ничего не делает — поведение миграции идентично."""


def _drop_tombstones(apps, schema_editor):
    """Reverse: tombstone-строки (item IS NULL) не переживают возврат
    Change.item к NOT NULL — удаляем их заранее (см. модульный docstring)."""
    apps.get_model("core", "Change").objects.filter(item__isnull=True).delete()


class Migration(migrations.Migration):

    dependencies = [
        ("core", "0003_pat"),
    ]

    operations = [
        migrations.AlterField(
            model_name="devicesession",
            name="previous_hash",
            field=models.CharField(blank=True, db_index=True, max_length=64, null=True),
        ),
        migrations.AddField(
            model_name="change",
            name="item_id_snapshot",
            field=models.CharField(blank=True, default="", max_length=26),
        ),
        migrations.AlterField(
            model_name="change",
            name="item",
            field=models.ForeignKey(null=True, on_delete=django.db.models.deletion.SET_NULL,
                                    related_name="changes", to="core.item"),
        ),
        # В reverse-порядке идёт ПЕРЕД возвратом Change.item к NOT NULL
        # (reverse выполняет операции в обратном порядке).
        migrations.RunPython(_forward_noop, _drop_tombstones),
        migrations.CreateModel(
            name="RefreshTokenHistory",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True,
                                           serialize=False, verbose_name="ID")),
                ("family_id", models.UUIDField(db_index=True)),
                ("token_hash", models.CharField(max_length=64, unique=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
            ],
        ),
    ]
