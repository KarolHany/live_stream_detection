import 'dart:isolate';
import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:tflite_flutter/tflite_flutter.dart';
import 'package:image/image.dart' as img;

class ScanController extends GetxController {
  late CameraController cameraController;
  late List<CameraDescription> cameras;
  
  Interpreter? interpreter;
  List<String> labels = [];
  
  var isCameraInitialized = false.obs;
  var detections = [].obs;
  bool isProcessing = false;
  bool isModelLoaded = false;
  
  // لضبط سرعة المعالجة (صورة كل 700 مللي ثانية لتجنب البطء)
  DateTime? lastProcessedTime;

  @override
  void onInit() {
    super.onInit();
    _prepareSystem();
  }

  _prepareSystem() async {
    await Future.delayed(const Duration(milliseconds: 600));
    await loadLabels();
    await initModel();
    await initCamera();
  }

  Future<void> loadLabels() async {
    if (labels.isNotEmpty) return;
    try {
      final String content = await rootBundle.loadString("assets/ai_models/detectionModel/classes.txt");
      labels = content.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      print("✅ Labels Loaded: ${labels.length} classes.");
    } catch (e) {
      print("❌ Labels Error: $e");
    }
  }

  Future<void> initModel() async {
    if (isModelLoaded) return;
    try {
      final options = InterpreterOptions()..threads = 4; // استخدام 4 مسارات للمعالجة
      interpreter = await Interpreter.fromAsset(
        "assets/ai_models/detectionModel/best_float16.tflite",
        options: options,
      );
      isModelLoaded = true;
      print("✅ Model Ready: ${interpreter!.getOutputTensor(0).shape}");
    } catch (e) {
      print("❌ Model Error: $e");
    }
  }

  Future<void> initCamera() async {
    if (await Permission.camera.request().isGranted) {
      cameras = await availableCameras();
      cameraController = CameraController(
        cameras[0],
        ResolutionPreset.low, // دقة منخفضة لسرعة المعالجة على A03s
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );

      await cameraController.initialize();
      
      cameraController.startImageStream((image) {
        final now = DateTime.now();
        // تقييد الإرسال: لا تعالج فريم جديد إلا بعد مرور 700ms من الفريم السابق
        if (!isProcessing && isModelLoaded && 
           (lastProcessedTime == null || now.difference(lastProcessedTime!).inMilliseconds > 700)) {
          
          lastProcessedTime = now;
          isProcessing = true;
          _runInferenceIsolate(image);
        }
      });

      isCameraInitialized.value = true;
      update();
    }
  }

  Future<void> _runInferenceIsolate(CameraImage image) async {
    final receivePort = ReceivePort();
    if (interpreter == null) return;

    try {
      await Isolate.spawn(_inferenceEntry, {
        'port': receivePort.sendPort,
        'image': image,
        'address': interpreter!.address,
        'labels': labels,
      });

      final List<Map<String, dynamic>>? results = await receivePort.first;
      
      if (results != null && results.isNotEmpty) {
        detections.value = results;
        update(); // تحديث الواجهة
        
        print("🔍 Found ${results.length} objects");
        for (var res in results) {
          print("🎯 [${res['label']}] - Confidence: ${(res['score'] * 100).toStringAsFixed(1)}%");
        }
      }
    } catch (e) {
      print("⚠️ Isolate Error: $e");
    } finally {
      isProcessing = false;
    }
  }

  static void _inferenceEntry(Map<String, dynamic> args) {
    SendPort port = args['port'];
    CameraImage image = args['image'];
    int address = args['address'];
    List<String> labels = args['labels'];

    try {
      final interpreter = Interpreter.fromAddress(address);
      
      // 1. تحويل وتصغير الصورة (سرعة قصوى)
      final img.Image convertedImage = _convertYUV420ToImage(image);
      final img.Image resizedImage = img.copyResize(
        convertedImage, 
        width: 640, 
        height: 640,
        interpolation: img.Interpolation.nearest // الأسرع
      );

      var input = _imageToMatrix(resizedImage);
      var output = List.filled(1 * 35 * 8400, 0.0).reshape([1, 35, 8400]);

      interpreter.run(input, output);

      List<Map<String, dynamic>> results = [];
      var rawOutput = output[0];

      // تحسين: i += 2 لتخطي فحص الصناديق المتلاصقة لتقليل الجهد 50%
      for (var i = 0; i < 8400; i += 2) {
        double maxScore = -1.0;
        int classId = -1;

        for (int j = 4; j < 35; j++) {
          if (rawOutput[j][i] > maxScore) {
            maxScore = rawOutput[j][i];
            classId = j - 4;
          }
        }

        // عتبة ثقة متوازنة (0.35)
        if (maxScore > 0.35 && classId >= 0 && classId < labels.length) {
          results.add({
            'label': labels[classId],
            'score': maxScore,
            'box': [rawOutput[0][i], rawOutput[1][i], rawOutput[2][i], rawOutput[3][i]]
          });
        }
        
        // إذا وجدنا 4 كائنات واضحة، نكتفي بهذا الفريم
        if (results.length >= 4) break;
      }

      results.sort((a, b) => b['score'].compareTo(a['score']));
      port.send(results.take(3).toList());
      
    } catch (e) {
      port.send(null);
    }
  }

  static img.Image _convertYUV420ToImage(CameraImage image) {
    final int width = image.width;
    final int height = image.height;
    final img.Image res = img.Image(width: width, height: height);
    
    // تحويل الألوان باستخدام العمليات الحسابية للأعداد الصحيحة
    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        final int uvIndex = (y ~/ 2) * (width ~/ 2) + (x ~/ 2);
        final int index = y * width + x;
        final yp = image.planes[0].bytes[index];
        final up = image.planes[1].bytes[uvIndex];
        final vp = image.planes[2].bytes[uvIndex];
        
        int r = (yp + (1.370705 * (vp - 128))).toInt().clamp(0, 255);
        int g = (yp - (0.337633 * (up - 128)) - (0.698001 * (vp - 128))).toInt().clamp(0, 255);
        int b = (yp + (1.732446 * (up - 128))).toInt().clamp(0, 255);
        res.setPixelRgb(x, y, r, g, b);
      }
    }
    return res;
  }

  static List<List<List<List<double>>>> _imageToMatrix(img.Image image) {
    var matrix = List.generate(1, (i) => List.generate(640, (y) => List.generate(640, (x) {
      final pixel = image.getPixel(x, y);
      return [pixel.r / 255.0, pixel.g / 255.0, pixel.b / 255.0];
    })));
    return matrix;
  }

  @override
  void onClose() {
    cameraController.dispose();
    interpreter?.close();
    super.onClose();
  }
}