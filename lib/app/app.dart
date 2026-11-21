import 'package:flutter/material.dart';
import '../features/multiview/screens/multiview_screen.dart';

class MatixPcobApp extends StatelessWidget {
  const MatixPcobApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Matix PCOB',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF090D14),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF3987FF),
          secondary: Color(0xFF16C79A),
          surface: Color(0xFF121A25),
        ),
        fontFamily: 'Arial',
      ),
      home: const MultiviewScreen(),
    );
  }
}