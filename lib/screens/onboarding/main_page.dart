import 'package:bsat/screens/onboarding/automate_splash.dart';
import 'package:flutter/material.dart';

import '../../components/onboarding_shell.dart';
import '../../utils/ui.dart';

class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key});

  @override
  State<OnboardingPage> createState() => OnboardingPageState();
}

class OnboardingPageState extends State<OnboardingPage> {
  @override
  Widget build(BuildContext context) {
    return OnboardingShell(
      step: 0,
      buttonLabel: 'Get started',
      onPressed: () =>
          Navigator.of(context).push(appRoute(const AutomatePageSplash())),
      child: Column(
        children: [
          Text(
            'Bingwa Sokoni Automation Toolkit',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 6),
          Text(
            'Sell data, SMS and minutes automatically, the moment a customer pays.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              height: 1.4,
              color: Theme.of(context).hintColor,
            ),
          ),
        ],
      ),
    );
  }
}
