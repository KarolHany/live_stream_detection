import 'package:flutter/material.dart';
import 'package:live_stream_detection/views/camera_view.dart';

void main() {
  runApp(const MyApp());
}
class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Live Stream Detection',
      home: CameraView(),
    );
  }
}