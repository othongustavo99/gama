// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'message.dart';

// **************************************************************************
// TypeAdapterGenerator
// **************************************************************************

class MessageAdapter extends TypeAdapter<Message> {
  @override
  final int typeId = 0;

  @override
  Message read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return Message(
      id: fields[0] as String,
      role: fields[1] as String,
      content: fields[2] as String,
      conversationId: fields[4] as String,
      timestamp: fields[3] as DateTime?,
      attachmentMetadataJson: fields[5] as String? ?? '',
      variants: fields[6] == null ? null : List<String>.from(fields[6] as List),
      selectedVariantIndex: fields[7] as int? ?? 0,
      // O campo foi adicionado depois de algumas mensagens já existirem.
      // Comparar com true tolera campo ausente/nulo sem descartar a mensagem.
      isTruncated: fields[8] == true,
      sourcesJson: fields[9] as String? ?? '',
      artifactsJson: fields[10] as String? ?? '',
      variantMetadata: fields[11] as List?,
    );
  }

  @override
  void write(BinaryWriter writer, Message obj) {
    writer
      ..writeByte(12)
      ..writeByte(0)
      ..write(obj.id)
      ..writeByte(1)
      ..write(obj.role)
      ..writeByte(2)
      ..write(obj.content)
      ..writeByte(3)
      ..write(obj.timestamp)
      ..writeByte(4)
      ..write(obj.conversationId)
      ..writeByte(5)
      ..write(obj.attachmentMetadataJson)
      ..writeByte(6)
      ..write(obj.variants)
      ..writeByte(7)
      ..write(obj.selectedVariantIndex)
      ..writeByte(8)
      ..write(obj.isTruncated)
      ..writeByte(9)
      ..write(obj.sourcesJson)
      ..writeByte(10)
      ..write(obj.artifactsJson)
      ..writeByte(11)
      ..write(obj.variantMetadata);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
