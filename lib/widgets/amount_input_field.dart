import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'number_format_text_input_formatter.dart';

class AmountInputField extends StatelessWidget {
  const AmountInputField({
    super.key,
    required this.label,
    required this.controller,
    this.validator,
    this.prefix = 'Rs ',
  });

  final String label;
  final TextEditingController controller;
  final String? Function(String?)? validator;
  final String? prefix;

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      scrollPadding: const EdgeInsets.only(bottom: 180),
      inputFormatters: <TextInputFormatter>[
        NumberFormatTextInputFormatter(decimalRange: 2),
      ],
      decoration: InputDecoration(
        labelText: label,
        prefixText: prefix,
      ),
      validator: validator,
    );
  }
}
