import 'package:bsat/screens/onboarding/updated_toolkit.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../components/onboarding_shell.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';

class AutomatePageSplash extends StatefulWidget {
  const AutomatePageSplash({super.key});

  @override
  State<AutomatePageSplash> createState() => AutomatePageSplashState();
}

class AutomatePageSplashState extends State<AutomatePageSplash> {
  @override
  Widget build(BuildContext context) {
    return OnboardingShell(
      step: 1,
      buttonLabel: 'Next',
      onPressed: () => Navigator.of(context)
          .push(appRoute(const UpdatedToolkitPageSplash())),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Text(
              'Automate everything!',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          const SizedBox(height: 14),
          const OnboardingFeature(
            icon: CupertinoIcons.tag_fill,
            color: kPrimaryColor,
            title: 'Offers',
            text: 'Dial *180*5*2*n*6*1# when I receive Ksh 20.',
          ),
          const OnboardingFeature(
            icon: CupertinoIcons.calendar,
            color: kErrorColor,
            title: 'Tasks',
            text: 'Dial a code at midnight for 3 consecutive days.',
          ),
          const OnboardingFeature(
            icon: CupertinoIcons.chat_bubble_text_fill,
            color: kIndigoColor,
            title: 'Replies',
            text: 'Send "Thank you for choosing us" to every customer.',
          ),
        ],
      ),
    );
  }
}
