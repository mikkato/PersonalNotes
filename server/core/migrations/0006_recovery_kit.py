# Recovery Kit (RECOVERY_KIT_DESIGN F2): три nullable AddField, reversible.

from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ('core', '0005_alter_item_id'),
    ]

    operations = [
        migrations.AddField(
            model_name='user',
            name='kit_fp',
            field=models.BinaryField(blank=True, max_length=16, null=True),
        ),
        migrations.AddField(
            model_name='user',
            name='kit_created_at',
            field=models.DateTimeField(blank=True, null=True),
        ),
        migrations.AddField(
            model_name='user',
            name='kit_updated_at',
            field=models.DateTimeField(blank=True, null=True),
        ),
    ]
