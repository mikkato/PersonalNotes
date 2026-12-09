# JNI-обёртки читаются нативным кодом ПО ИМЕНИ полей (GetFieldID в
# libsherpa-onnx-jni.so / libvosk.so). R8 переименовывает поля data class'ов
# (decodingMethod -> a) и распознавание падает с «Failed to get field ID for
# decodingMethod». Классы sherpa/vosk не должны обфусцироваться целиком.
-keep class com.k2fsa.sherpa.onnx.** { *; }
-keep class org.vosk.** { *; }
